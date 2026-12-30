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
- root 与安全模式互斥；root 与 tawcroot/Direct 也不叠加——root 模式使用 root-PRoot 或 root-chroot 计划，改变的是内核身份与容器入口，而不是 tawcroot/Direct。

启动日志只记录 `launching through su -c (kernel uid 0; arguments and environment redacted)`，不把带 token 的环境写进日志。

### 2.1 root-chroot

root 用户可在设置 → 开发者选项把「Root 启动方式」从默认的 **PRoot** 改为 **chroot**。`ChrootLaunch` 在 `su -c` 中先进入应用自己的 mount namespace（`nsenter -t <app pid> -m`），再 `unshare -m` 执行：

```sh
exec /system/bin/nsenter -t <app pid> -m /system/bin/unshare -m /system/bin/sh -c 'mkdir -p <rootfs>/proc ...; mount -o bind /proc <rootfs>/proc; ...; exec /system/bin/chroot <rootfs> /usr/bin/env -i ... /bin/sh -c ...'
```

- 只用 Android 自带的 toybox `nsenter` / `unshare` / `mount` / `chroot`。应用的 mount namespace 是 init 共享挂载的从属（slave）；toybox `unshare -m` 只复制挂载表、不会改成 private，从 init 的共享命名空间直接 `unshare` 会把下面的 bind 挂载传播回 init 和应用的命名空间，进程退出后仍留在 rootfs 里。先 `nsenter` 到应用命名空间再 `unshare`，新的绑定只能留在引擎自己的命名空间里，进程退出后自动消失。`ChrootLaunch.available` 还会检查覆盖 rootfs 的那层挂载是否带 `shared:`，是则不用 chroot、回退 root PRoot，而不是带着传播风险挂载。
- 历史遗留：旧版本泄漏在 `<rootfs>` 下的挂载会在 `RootOwnership` 回收属主前先逐个 `umount -l`，仍有残留则回收失败而不是继续 `find`（否则会走进 `/proc`、`/sys` 与整个 `/sdcard`）；维护路径（安装/重置/容器更新）的回收超时放宽到 60 秒。
- 进入 chroot 前启动前会做一次 `su -c 'nsenter -t <app pid> -m -- unshare -m sh -c "chroot <rootfs> /usr/bin/true"'` 预检；工具缺失、预检超时/拒绝、或 chroot 启动后在收到 token 前退出，都会记录原因并自动回退到 **root-PRoot**（root 身份不变）。失败记录 `rootChrootFailedRuntime` 以“运行时版本:App versionCode”为键，升级 App 会再试一次，用户重新选择 chroot 也会再试。
- guest 命令仍从 manifest 的 `/usr/bin/env` 之后截取，环境/参数不重拼；`/root` 为工作目录，用户数据与 PRoot 模式共用同一 rootfs。
- 状态新增 `rootLaunchMode`（`proot` / `chroot`）、`rootChrootActive`、`rootChrootFallbackReason`（`chrootUnavailable` / `chrootTimeout` / `chrootFailed`）；`rootRuntimeActive` 仍是 root 身份的总开关。
- 普通权限用户不经过这些分支，继续使用 PRoot/tawcroot/Direct；`setRootLaunchMode` 要求引擎已停止。
- 开发者选项提供「检测 chroot 兼容性」（`checkChroot`）：后台检查 su、`/system/bin/{nsenter,unshare,chroot,mount,sh}` 是否可执行并跑一次 chroot 预检，返回 `su`、`suPath`、`tools`、`preflight`、当前模式与回退原因；不会重启引擎，可能需要 root 授权。
- 最近一次成功启动耗时与启动方式记录在 `lastStartupMs` / `lastLaunchMethod`，引擎页「上次启动」显示，便于对比 PRoot 与 chroot。

## 3. 进程清理

root 进程的 uid 是 0，应用 UID 的 `/proc` 扫描和 `Os.kill` 都不再适用。因此 root 模式使用 `RootLaunch.terminate(rootfs)`：

1. 先读 `rootfs/tmp/dsh-web.pid`，只在该 PID 的 `/proc/<pid>/root` 等于本 rootfs、`/proc/<pid>/exe` 位于本 rootfs 下或 argv 含 `--rootfs=<本 rootfs 的规范化绝对路径>` 时才杀，避免 PID 复用误杀无关进程（PRoot 的 `SIGKILL` 不会执行它的退出清理）。
2. 再用两次 `grep -lF` 一次扫完 `/proc/[0-9]*/environ`（值含 `DSH_GO_RUNTIME_ROOT=<本 rootfs>` 的引擎子进程）与 `/proc/[0-9]*/cmdline`（含本 rootfs 路径的 PRoot/chroot 包装进程），按命中 PID 逐个杀。不能逐 PID 起子进程读 `/proc`：1000+ 进程时 shell 循环会超过 30 秒超时，清理失败会让启动卡住重试。自身 PID 与 `$PPID` 排除执行清理脚本的 `su`/`sh` 自身。
3. 启动前和退出后都执行同一脚本，崩溃遗留的 root PRoot 不会跨启动存活。

回收触发：root 启动前与退出后（`RootRunMarker` 的 `rootRunActive` 标记）或 rootfs 里仍有 `tmp/dsh-web.pid`。PID 文件覆盖尚无该标记的旧版本升级；标记让正常启动在无残留时免去一次 `su` 扫描。脚本按上面的身份条件核对后才 `kill -9`，清掉 pid 文件。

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
| `rootLaunchMode` | `proot`（默认）/ `chroot`（root 启动方式，下次启动生效） |
| `rootChrootActive` | 当前进程确实是 root-chroot |
| `rootChrootFallbackReason` | `chrootUnavailable` / `chrootTimeout` / `chrootFailed`，已回退 root-PRoot |

改变开关要求引擎已停止（与 Direct/tawcroot 相同）。开启时在后台 worker 里探测，不会卡主线程；失败会提示“授权被拒绝或超时”。

## 4.1 与上游通用 Root 基建的关系

上游 `root/`（插件声明 `host-root` 能力后可用）提供独立的 UID 0 终端、文件服务、PTY 与 root 自更新；本节的“以 root 运行引擎”是开发者选项里的启动方式，两者互不替代：前者给插件/终端一次显式的高权限动作，后者让整个 DSH 引擎及其子进程以真实 uid 0 运行。引擎停止/重置/恢复插件时 `RuntimeController` 同时通知 `RootController` 与 `RootAccessGate`，两种 Root 状态不会各说各话。

## 5. 风险

容器内所有进程都是系统最高权限：`dsh`、插件、模型生成的命令都包括在内。只应在自己完全信任的 root 设备上开启；关闭开关后新启动恢复应用身份。

## 5.1 属主回收（root → 应用身份）

root 运行写下的文件属主是 `uid 0`。应用身份（`uid 10xxx`）即使有目录写权限也**写不动它**（内核 DAC：非属主且无 `w` 位），所以“关掉开关再启动”会让 guest 面对一个事实上只读的 rootfs。这不是理论问题：本机实测 `su -c 'echo x >> <uid0 文件>'` 为 `Permission denied`，改回 app uid 后同一命令返回 0。

`RootOwnership`（`runtime/RootOwnership.kt`）负责把树还回来：

- 只跑 `chown`，仍用 `RootLaunch` 同一套单引号 `su -c` 拼装；guest 不解析任何文件名。
- `find <tree> ! -user <uid> -exec chown -h <uid>:<uid> {} +`：Android 的 toybox `find` 不支持 `-uid`，只认 `-user`；`-h` 让软链接改自身而不是目标。root 容器能 chown 任意 uid，所以按“不是应用 UID”判断，不只挑 uid 0。
- 覆盖两棵树：整个应用私有文件目录 `filesDir`（rootfs 在它下面，且 root 进程的 `HOME` 与工作目录就是它，会话、插件、配置都写在里面）与 `cacheDir/proot-tmp`（root 进程的 PRoot 胶水目录，不回收则应用侧 prune 删不掉）。
- 触发点四处，覆盖正常、崩溃与维护路径：启动前（待回收标记仍在，说明上次崩溃跳过了 stop；非 root 启动会先用 `RootLaunch.terminate` 杀掉应用 UID 看不到的 root 残留进程再回收）、waiter 在进程树收尾线程结束后（正常 stop 与自行退出共用这一处）、以及 `install` 与 `reset` 在重装/重置删除 rootfs 之前（崩溃后没再启动就直接升级或重置也能回收；这些入口回收失败会直接报错，不会带着不可写的树继续）。
- 标记是 `dsh_root_access/ownershipPending`：只在前一次确实以 root 启动时置位，所以从未开过 root 的用户不会被调一次 `su`（避免无谓的授权弹窗）。
- 代价可忽略：本机 24,201 条目的树首次回收 0.79s，已回收时 0.19s。

未做的取舍：`chcon` 没有纳入。root 写下的文件 SELinux 标签是 `app_data_file:s0`（丢了应用的 category），但实测**只靠 `chown` 就能让应用身份读写**，因此不引入一次额外的全树 `chcon`。通过 `PhoneStorage` 绑定的 `/sdcard` 是 FUSE 共享存储，不由这里 `chown`（不能把用户整块存储改属主），其写入归属由 MediaProvider 的挂载决定。

## 5.2 本地桥的 peer 身份

root 模式下引擎以 kernel uid 0 运行，guest 连回应用进程内的桥时 `SO_PEERCRED`（以及 loopback 回退时的 `/proc/net/tcp` uid 列）看到的是 `0`，而不是应用 uid。本机实测这些连接被拒（`phone bridge: refused a connection from uid 0`，relay 回退 loopback 后 `EPIPE`）。

`isEnginePeer(uid, appUid)`（`runtime/EnginePeer.kt`）放行 `uid == appUid || uid == 0`，用于两座桥：

- `PhoneBridge` 的 abstract socket 与 loopback TCP 两条 accept 路径；
- `SiwcStoreBridge`（OpenAI 登录凭据的本地存储；此前它静默拒绝 uid 0，root 模式下登录会失败）。

放行 uid 0 不扩大攻击面：uid-0 进程本来就能读应用数据、ptrace 应用进程；两座桥各自的凭据门禁不变（`PhoneBridge` 要求每轮启动随机生成的 hello token 并做常量时间比较，`SiwcStoreBridge` 要求 HMAC challenge）。其它 uid 与读不到 uid 的 `-1` 照旧拒绝。

## 6. 验证

本机（arm64 设备内的 Debian chroot）已通过的检查：

- `flutter analyze`：0 error；46 条 `exists` 弃用提示均为既有代码。
- `app/test/runtime/runtime_status_root_test.dart`：4 passed，覆盖旧宿主缺字段、诊断字段往返、回退原因保留、非 `true` 一律为假。
- `:app:compileArm64DebugKotlin`：BUILD SUCCESSFUL，用 AGP 9.1.0 / Kotlin 2.4.0 真实工具链编译 `RuntimeController`、`RuntimePlugin`、`DshProcess`、`RootAccess`、`RootLaunch`。
- `:app:testArm64DebugUnitTest`：`EnginePeerTest` 2 + `RootLaunchTest` 7 + `RootOwnershipTest` 3，JUnit 报表 0 failures（含 POSIX `sh -n` 语法检查）。
- 属主回收脚本在真机上用真实 `su` 核对过：root 写出的文件应用身份追加写入为 `Permission denied`，执行同一段 `find ! -user -exec chown -h` 后成功；软链接只改链接自身（目标未动）；二次执行幂等（0.19s）。
- 真机端到端（PKX110 / Android 16 / arm64 debug APK，按 `docs/testing/on-device-build.md` 的 qemu-user 流程构建）：
  - 开 root → `launch method: root-proot`（`su -c`，kernel uid 0）→ `DSH is listening`（20.7 s）；phone bridge 监听后日志不再出现 `refused a connection from uid 0`，登录行 5 秒后的 `checkReached` 也没有出现回退日志（`authenticatedConnections > 0`）；→ 停止 → `DSH exited with code 137`，日志 `root ownership handed back to the app UID (exited)`，`ownershipPending=false`。
  - 关 root → `launch method: tawcroot` 以应用身份启动成功（`DSH is listening`，3284 ms）→ 正常停止（exit 0）。

完整 APK 在本机（arm64，无 x86_64 宿主）通过 `docs/testing/on-device-build.md` 的 NDK shadow + qemu-user 流程构建；x86_64 主机或 CI 不需要这层包装。
