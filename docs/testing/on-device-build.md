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

## What cannot be verified here

`assembleDebug` stops at `package:jni`'s CMake step. The NDK ships only
`toolchains/llvm/prebuilt/linux-x86_64`; there is no x86_64 emulation on the device
(`box64`/`qemu-x86_64` absent, no binfmt handlers). Any plugin that compiles C/C++ hits
the same wall, so a full APK must be built on an x86_64 host or in CI.

Consequences for the root runtime feature: the Kotlin compiles and its unit tests pass,
but nothing here proves the APK links, installs, or that `su` authorization works on a
real rooted device. Those need a device run.
