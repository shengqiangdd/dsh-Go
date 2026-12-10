# Root 运行时（Eta 同款）

dsh-Go 的 root 支持沿用 Eta 的模型：**授权是用户的一次显式动作，启动只读已记住的结论**。root 不是“加速启动”，而是把引擎放进真实内核身份里运行。

“只读结论”指不会为了启动重新弹授权框；应用进程内首次 root 启动会用 4 秒上限确认旧授权仍有效（见下），之后同一进程内的启动直接复用内存里的结论。

## 1. 能力探测

`RootAccess`（`app/android/.../runtime/RootAccess.kt`）负责：

- 在 `/system/bin/su`、`/system/xbin/su`、`/sbin/su`、`/debug_ramdisk/su`、KernelSU/APatch/Magisk 的常见路径及 `PATH` 中寻找可执行的 `su`。
- 只在用户打开开关时执行一次 `su -c id -u`（60 秒超时，输出必须为 `0`）。这次探测才会触发管理器的授权弹窗。
- 把结果写入 `dsh_root_access` 偏好；应用进程内的首次 root 启动会用 4 秒上限复核一次已记住的授权（有效授权立即返回，不弹窗），之后启动只读结论。
- 授予状态丢失（用户在管理器里撤销）或复核超时时，下一次启动不会失败：复核会清掉旧结论，`DshProcess` 记录 `rootPermissionLost` / `rootUnavailable`，按普通应用身份启动，设置页显示原因。

## 2. 启动路径

`RootLaunch.wrap()` 把**已经组装好的** PRoot argv 与环境变量包成一条 `su -c` 脚本：

```sh
cd '<filesDir>' || exit 125; export 'PATH'='...'; ...; exec '/data/.../libproot.so' '--rootfs=...' ...
```

- 参数和环境值全部使用 POSIX 单引号转义；不拼接用户输入。
- `su` 会重置环境，因此环境变量在脚本内 `export`，而不是依赖 `ProcessBuilder.environment()`。
- 程序仍用 `exec`，不会多一层常驻 shell。
- root 与安全模式互斥；root 与 tawcroot/Direct 也不叠加——root 模式固定使用 PRoot 计划，改变的是内核 uid，而不是启动格式。

启动日志只记录 `launching through su -c (kernel uid 0; arguments and environment redacted)`，不把带 token 的环境写进日志。

## 3. 进程清理

root 进程的 uid 是 0，应用 UID 的 `/proc` 扫描和 `Os.kill` 都不再适用。因此 root 模式使用 `RootLaunch.terminate(rootfs)`：

1. 先读 `rootfs/tmp/dsh-web.pid` 杀掉 guest node（PRoot 的 `SIGKILL` 不会执行它的退出清理）。
2. 再遍历 `/proc/*/cmdline`，只杀 argv 含 `--rootfs=<本 rootfs 的规范化绝对路径>` 且 `/proc/<pid>/exe` 指向 PRoot（`*proot*`）的进程；`exe` 条件排除执行清理脚本的 `su`/`sh` 自身。
3. 启动前和退出后都执行同一脚本，崩溃遗留的 root PRoot 不会跨启动存活。

非 root 路径完全保留原有的捕获式 uid 清理，不混用两套所有权判断。

## 4. 开关与状态

设置 → 开发者选项 → “以 root 运行引擎”：

| 状态 | 含义 |
| --- | --- |
| `rootRuntimeEnabled` | 用户上次明确开启（偏好） |
| `rootRuntimeAvailable` | 找到可执行的 `su` |
| `rootRuntimeGranted` | 上次探测得到 uid 0 |
| `rootRuntimeActive` | 当前进程确实以 root 启动 |
| `rootRuntimeStatus` | `unknown` / `unavailable` / `notRequested` / `granted` / `denied` / `timedOut` |
| `rootRuntimeFallbackReason` | `rootUnavailable` / `rootPermissionLost` |

改变开关要求引擎已停止（与 Direct/tawcroot 相同）。开启时在后台 worker 里探测，不会卡主线程；失败会提示“授权被拒绝或超时”。

## 5. 风险

容器内所有进程都是系统最高权限：`dsh`、插件、模型生成的命令都包括在内。只应在自己完全信任的 root 设备上开启；关闭开关后新启动恢复应用身份，但 root 运行期间写下的 root 属主文件不会被自动改回。

## 6. 验证

本机（arm64 设备内的 Debian chroot）已通过的检查：

- `flutter analyze`：0 error；46 条 `exists` 弃用提示均为既有代码。
- `app/test/runtime/runtime_status_root_test.dart`：4 passed，覆盖旧宿主缺字段、诊断字段往返、回退原因保留、非 `true` 一律为假。
- `:app:compileArm64DebugKotlin`：BUILD SUCCESSFUL，用 AGP 9.1.0 / Kotlin 2.4.0 真实工具链编译 `RuntimeController`、`RuntimePlugin`、`DshProcess`、`RootAccess`、`RootLaunch`。
- `:app:testArm64DebugUnitTest --tests "*RootLaunchTest*"`：7 passed（JUnit 报表确认），含 POSIX `sh -n` 语法检查。

本机无法完成 `assembleDebug`：NDK 只带 `linux-x86_64` 宿主工具，设备是 arm64 且没有 x86_64 模拟层，`package:jni` 的 CMake 步骤无法执行。完整 APK 需要在 x86_64 主机或 CI 构建；真实设备的 `su` 授权与进程清理仍需真机冒烟。环境细节见 `docs/testing/on-device-build.md`。
