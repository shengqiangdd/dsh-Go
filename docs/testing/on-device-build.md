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

## 快速迭代（已配置好的 build copy）

首次全量构建后，Gradle 和 Flutter 的缓存都在 `/root/build/dsh-Go` 里。只改 Dart/资源
时增量构建约 2–3 分钟；改 Kotlin 时先 `:app:compileArm64DebugKotlin`，再构建 APK。
把源码同步、构建、复制和校验收进一条命令：

```sh
DSH_BUILD_DIR=/root/build/dsh-Go \
DSH_OUT_DIR=/sdcard/Download/DSH-Go \
DSH_APK_NAME=dsh-go-2.2.0-test-arm64-v2.apk \
bash tooling/build-test-apk.sh
```

- 脚本只同步 `app/lib`、`app/test`、`app/assets`、`app/android/app/src` 和
  `pubspec*`/`l10n.yaml`，不会覆盖 build copy 里的 `local.properties`、
  `gradle.properties`、`gradlew` 或 `runtime/out`；它保留文件 mtime、不删除目标
  目录，所以只改 Dart 时不会让 Gradle 重编 Kotlin。
- `DSH_ANALYZE=1` 会在构建前跑 `dart analyze`；`DSH_INSTALL=1` 在 PATH 有 `adb` 时
  直接 `adb install -r -d`。没有 `adb` 时把 APK 放到输出目录，在会话里点开交付文件
  安装即可；不要再用文件管理器逐层点选。
- 构建后脚本打印 SHA-256 和 `aapt2` 的 package/versionCode，交付前据此确认版本。
- Kotlin 单测可用 `:app:testArm64DebugUnitTest --tests "*ChrootLaunchTest"` 等定向
  运行；qemu 下 Kotlin 编译较慢，能在 Dart 测试覆盖的改动不要反复触发全量 Kotlin
  编译。

## 构建卡死的原因与防护

全量 `flutter build apk` 会同时拉起 Gradle（约 2 GB）、Kotlin 编译、Flutter/Dart
前端和 qemu-x86_64 的 NDK 工具；这些进程在 15 GB 手机上和 Android 系统、其他 App
抢内存，swap 被吃满后整机就会卡死。之前构建结束后 Gradle/Kotlin daemon 还会驻留
约 2 GB，所以越构建越容易卡。现在脚本做了四件事：

- `DSH_DART_ONLY=1`：只改 Dart/资源时走 `flutter build bundle` + 重打包现有 APK +
  `apksigner`，完全不启动 Gradle/Kotlin/NDK/qemu；用 base APK 的 native 代码，
  并用 `android/app/src` 哈希防止 Kotlin 改动后误用旧包。
- 全量构建强制低内存：Gradle `-Xmx2048m`、`parallel=false`、`workers.max=1`、
  `org.gradle.daemon=false`、Kotlin `in-process`。
- 构建前后停止 Gradle/Kotlin daemon；内存低于 `DSH_MEMORY_ABORT_MB`（默认 1000）
  时 watchdog 杀掉构建进程组，宁可构建失败也不拖死手机。
- `--no-pub` 避免每次重新解析依赖；只有 `pubspec*` 变化时才跑 `pub get`。

实测：全量构建 177 秒、最低可用内存约 1.26 GB；Dart-only 构建最低可用内存约
3.8 GB。Dart-only 产物沿用 base APK 的 versionCode 和 native 代码，安装前可在
会话里直接点开。

如果 Kotlin 编译报插件源码里的符号找不到（例如 `android_file_picker` 的
`LostDataStore`、`mobile_scanner` 的回调），是增量插件缓存坏了；删除
`app/build`、`app/android/app/build`、`app/android/.gradle` 后重新全量构建即可，
不要改 pub 缓存里的插件源码。

## 后台屏验收测试包

先运行 `bash tooling/test-apk-info.sh <apk>`，记下打印的
`expected device version: 2.2.0 (构建号)` 和 sha256。真机验收不要占用主屏：

- 用后台屏打开测试包（`mcp__phone__open` 的 `background: true`），并只用
  `mcp__phone__screen(background: true)` 读屏；不要在后台屏用坐标手势。
- 固定版本路径：`对话列表 → 设置 → 帮助与关于 → 关于 DSH Go`，读
  `版本 2.2.0 (构建号)`；版本名相同也要比较构建号。
- 能预见的导航用后台屏 `run` 批量执行，选择器用完整可见文字；每批结束后看返回屏。
- 如果后台屏变成 OCR-only（控件树为 0），或提示 App 已回到主屏，说明后台屏不可
  交互：停止操作，请用户按 Home 把 App 留在后台，不要改点主屏。
- 启动本机引擎做 UI 验收时优先用低档模型；没有 API Key 时发消息仍会创建会话并
  显示错误，可用于核对界面，不必迁移整套数据。

## What still cannot be verified here

The APK links and is well-formed, but nothing in this environment proves runtime
behaviour: whether `su` authorization is granted on a real rooted device, whether the
Go backend starts, or whether the runtime UI drives it. Those need an install + device
run.
