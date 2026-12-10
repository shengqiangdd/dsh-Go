# Building and verifying on an arm64 Android device

This machine has no x86_64 host: every build step runs on the phone itself, inside a
Debian chroot. That works for Dart and Kotlin, but not for native C/C++ — see the limit
at the end before promising an APK from here.

Toolchain (installed by `tooling/setup-toolchain.sh` into `$HOME/dev`):

| Piece | Version | Path |
| --- | --- | --- |
| Flutter | 3.47.7 (Dart 3.13.5) | `/root/dev/flutter` |
| JDK | Temurin 17.0.20.1 | `/data/local/tmp/eta/.tooling/jdk17` (the `/root/dev/jdk-17` copy is x86_64 and cannot exec) |
| Android SDK | platforms 34–37, build-tools 34/36, NDK 30 | `/data/local/tmp/eta/.tooling/android/sdk` (`local.properties`, `tooling/env.sh`) |
| Gradle | 9.3.1 via the wrapper | `gradle/wrapper` is gitignored; copy `gradlew` from `flutter/bin/cache/artifacts/gradle_wrapper` |
| CMake / Ninja | 3.31.6 / 1.12.1 from apt | shimmed into the SDK's `cmake/3.22.1` |

## Two environment fixes

`/workspace` is a FUSE mount with `noexec`, so `./gradlew` cannot run there. Build from a
copy on the native filesystem:

```sh
rsync -a --delete --exclude build --exclude .dart_tool /workspace/dsh-Go/ /root/build/dsh-Go/
```

`sdkmanager "cmake;3.22.1"` downloads host **x86_64** binaries; on arm64 they die with
`Exec format error`, which surfaces as a CMake configure failure for `package:jni`.
`install_cmake_shim` in `tooling/setup-toolchain.sh` keeps those binaries as
`cmake.x86_64`/`ninja.x86_64` and writes wrappers to the native `cmake`/`ninja`.

## What is verified here

```sh
cd /root/build/dsh-Go/app
flutter pub get
flutter analyze                          # 0 errors; 46 pre-existing `exists` deprecation infos
flutter test test/runtime/runtime_status_root_test.dart
./android/gradlew :app:compileArm64DebugKotlin
./android/gradlew :app:testArm64DebugUnitTest --tests "*RootLaunchTest*"
```

`compileArm64DebugKotlin` is the real Kotlin toolchain (AGP 9.1.0, Kotlin 2.4.0), not a
standalone `kotlinc` run: it type-checks `RuntimeController`, `RuntimePlugin`,
`DshProcess`, `RootAccess` and `RootLaunch` against the app's own classpath.

## Building the APK on the phone (works, via qemu-user)

The NDK ships only `toolchains/llvm/prebuilt/linux-x86_64`, and this kernel has no
`binfmt_misc`, so an x86_64 ELF cannot be exec'd directly. `qemu-x86_64`
(`qemu-user-static`) runs them, but a naive per-binary wrapper is not enough — three
things break, each with a distinct error:

1. **clang re-execs itself** for `-cc1` and for the linker, by absolute path, so the
   wrapper is bypassed: `clang-21: error: unable to execute command: No such file or
   directory`. Fix: pass `-fintegrated-cc1` (frontend stays in-process) and
   `--ld-path=<shadow>/bin/ld.lld` (the link step then goes through a *script*, which the
   kernel can exec via its shebang).
2. **argv[0] matters twice.** `lld` selects its driver from argv[0] (`lld` → "lld is a
   generic driver", must be `ld.lld`), and it derives its resource dir from argv[0]'s
   dirname (bare `-0 ld.lld` → `cannot open lib/clang/21/lib/.../libclang_rt.builtins.a`).
   Fix: `qemu-x86_64 -0 <shadow>/bin/<name>` — the full path, not the basename.
3. **`ndkVersion` vs `source.properties`.** `package:jni` pins NDK `28.2.13676358` while
   only `30.0.16248370` is installed; AGP compares the requested version against the
   directory's `Pkg.Revision` and fails with `CXX1104`. The shadow keeps the real 30 dir
   and adds a `28.2.13676358` dir whose `source.properties` is the real stub, every other
   entry symlinked back to 30.

```sh
NDK=$ANDROID_HOME/ndk
sh tooling/make-ndk-shadow.sh "$NDK/30.0.16248370" /root/ndk-shadow/30.0.16248370
S30=/root/ndk-shadow/30.0.16248370 S28=/root/ndk-shadow/28.2.13676358
mkdir -p "$S28" && cp "$NDK/28.2.13676358/source.properties" "$S28/"
for e in "$S30"/*; do n=$(basename "$e"); [ "$n" = source.properties ] || ln -s "$e" "$S28/$n"; done
# app/android/local.properties: ndk.dir=/root/ndk-shadow/28.2.13676358
flutter build apk --debug --flavor arm64 --target-platform android-arm64
```

Measured result on PKX110 (SM8750, Android 16):
`build/app/outputs/flutter-apk/app-arm64-debug.apk`, 165 MB, 15 `lib/arm64-v8a/*.so`,
`aapt2 dump badging` and `apksigner verify` both clean, debug-signed. Wall clock ≈ 20 min
under qemu — usable for a one-off, not for iteration.

## What still cannot be verified here

The APK links and is well-formed, but nothing in this environment proves runtime
behaviour: whether `su` authorization is granted on a real rooted device, whether the
Go backend starts, or whether the runtime UI drives it. Those need an install + device
run.
