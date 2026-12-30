# 引擎自动更新

只换「引擎层」：`ENGINE_PATHS` 的 15 个路径（`opt/dsh`、`opt/node`、`opt/dsh-go`、`etc/dsh-app`、`etc/profile.d/dsh-app.sh`、`usr/local/lib/node_modules/pnpm` 和 `usr/local/bin/{dsh,node,npm,npx,corepack,pnpm,pnpx,pn,pnx}`）。Ubuntu、Python 和用户装的 apt/pip 包是 base 层，不走这个通道；换 base 走 APK 里的整份 runtime，或走手动、需确认的[容器更新](container-update.md)（新 base + engine，保留 `/root`，不保留 `/root` 外的系统软件）。

前提：**只在本机没有会话在跑（空闲）时安装**，见 §4。

状态：已实现（Android 本机引擎；App 侧检查、下载、空闲门、原生安装与发布工具均已落地）。

## 1. 已有基础

| 已有 | 位置 | 缺口 |
|---|---|---|
| `EngineUpgrade.activate()`：前向、可恢复的引擎事务 | `app/android/.../runtime/EngineUpgrade.kt` | 只被 `RuntimeInstaller.install()` 从 APK assets 的 `staging` 调用 |
| `checkEngineCompatibility()`：`baseId` / `abi` / `os-release` / `python3Sha256` 校验 | `RuntimeUpgradeCompatibility.kt` | 只对 APK 内置 manifest 调用 |
| `RUNTIME_LAYERS=1`：能出 base + engine 两层（schema 2，带 `layers` / `baseCompatibility`） | `runtime/build-runtime.sh`、`runtime/lib/rtbuild.py` | 默认 `0`（注释写着等 Android/host 验证），没有发布出口 |
| `upgrade.paths` 必须**恰好**等于 `ENGINE_PATHS` | `EngineUpgradeSpec.validate()` | |
| APK 更新通道 / 下载 / 哈希 / 镜像 | `app/lib/update/` | 和 runtime 无关 |

`RuntimeInstaller.install()` 只读 `context.assets` 的 `assets/runtime/manifest.json`；联网获取引擎层由 `app/lib/runtime/engine_update*.dart` 负责，原生侧只接收已校验的归档。

## 2. 更新清单（engine feed）

`https://dl.chimneys.ai/engine/<abi>/update.json`（与现有 `update.json` 同源；GitHub Release 里放一份同内容的备份）。一份文件只对一个 abi：

```json
{
  "schema": 1,
  "abi": "arm64-v8a",
  "offers": [
    {
      "sequence": 7,
      "runtimeVersion": "r16-dsh0.3.1-node24.22.3-ubuntu24.04.5-<hash>",
      "dshVersion": "0.3.1",
      "nodeVersion": "24.22.3",
      "baseId": "<64 hex>",
      "ubuntuVersion": "24.04.5",
      "publishedAt": "2026-12-20T00:00:00Z",
      "notes": "……",
      "archive": { "name": "engine-arm64-v8a-r16-dsh0.3.1.tar.xz", "size": 123456789, "sha256": "<64 hex>" }
    }
  ]
}
```

- `baseId` 必须等于本机 `etc/dsh-app/runtime.json` 的 `upgrade.baseId`；对不上就忽略这条（base 不同不能跨）。
- `runtimeVersion` 是内容哈希，**不能比大小**。可用性只看 `sequence`（同一 abi 单调递增；发版脚本取上一份 `update.json` 的 max + 1）。App 把装过的 sequence 记在 `runtime/engine.update.json`。
- 清单只列「已经 rebase 过补丁、验证过的 DSH 版本」。它不是 npm `latest` 的镜像：`runtime/patches/pins.json` 对每个 DSH 版本校验所有 `.diff` 的 before/after 哈希，未审版本 `build-runtime.sh` 直接失败。UI 可顺带显示「官方 npm 最新 x，DSH Go 适配版 y」作提示，但绝不直接安装官方包。
- 不新增签名体系：和 APK 更新同一个信任模型（HTTPS 同源 + sha256）。可选再加一层：sha256 必须与 GitHub Release 的 `SHA256SUMS` 一致。

## 3. 谁生成

- `runtime/build-runtime.sh` 已有 `RUNTIME_LAYERS=1`，产出 `base-<abi>.tar.xz` + `engine-<abi>.tar.xz` 与 schema 2 manifest（`layers`、`baseCompatibility`）。
- `tooling/engine_assets.py`：读 schema 2 manifest，把引擎层归档复制成带版本的文件名（`engine-<abi>-<runtimeVersion>.tar.xz`，同一路径永不复用不同字节），生成 `engine/<abi>/update.json` 与 `SHA256SUMS`（`sequence` 接着上一份）。
- `services/share-worker/scripts/publish-engine.sh <engine 目录>`：校验目录、确认线上 feed 是本地的子集（不倒退），把归档、`SHA256SUMS`、`update.json` 依次传到公开下载桶 `dshgo-dl` 的 `engine/<abi>/`，再回下载核对；`--dry-run` 只打印步骤。
- 触发时机：维护者把 `DSH_VERSION` 与 `pins.json` 的补丁 rebase 完、`RUNTIME_LAYERS=1 runtime/build-runtime.sh` 通过后手动跑。不做「官方 npm 出什么就自动构建」——补丁门禁过不了。

## 4. 客户端流程与「空闲」门

### 4.1 空闲门

`engineUpdateIdle(...)` 做成纯函数（`app/lib/runtime/engine_update_policy.dart`），输入全部来自现有状态，单测可穷举：

| 条件 | 来源 | 说明 |
|---|---|---|
| 本机引擎在跑，或装着没跑 | `localRuntimeProvider.status.phase` | `running` / `installed` 可更新；`installing` / `starting` / `stopping` / `error` 不行 |
| 没有 `running` 的会话 | `sessionsProvider.notifier.allSessions` | 用 `allSessions`，**包括被列表隐藏的 `origin == 'subagent'` 子会话**；`sessionsProvider` 的可见列表不含它们 |
| 没有长时后台任务 | `status.backgroundTask?.longRunning != true` | Android 的 long-running task 阶段 |
| 没有手机操控任务 | `ref.watch(phoneProvider).status.task.active == false` | |
| 没有 root 维护锁 | `status.rootMaintenanceEnabled == false` | |
| 没有正在进行的引擎安装 | `phase.isBusy` 已排除 | |
| （建议）App 在前台 | `AppLifecycleState.resumed` | 后台不启动安装；回到前台再检查 |

「最近 30 秒内会话列表变过」可以作附加静默期，但不必须：装之前的那一刻重新读一次，变了就放弃。

### 4.2 流程

1. **查**：App 启动 / 回前台时（节流 24h，同 APK 更新），GET feed → 找 `abi` 相同、`baseId` 相同、`sequence` 大于本地记录的那条。没有 → 无。
2. **下**：`filesDir/runtime-engine/<runtimeVersion>.tar.xz.tmp` → 核对 size + sha256 → rename 成 `.tar.xz`。下载中引擎照常跑。
3. **等**：`engineUpdateIdle(...) == true` 才继续。否则保持「已就绪，等空闲」。下载完成的 offer 记在 `SharedPreferences` 的 `engine_update_pending`，App 被杀后下次启动先恢复它再走空闲门，不会被 24 小时节流挡住。
4. **停**：`EngineControl.stopAndWait`（现有 `_stopAndWait` 的公开版，20s 超时）。**停之前再判一次空闲门**；不空闲就放弃。
5. **装**（native，`RuntimeController.installEngineUpdate`，与 `install` 同样的互斥）：
   - 确认仍无 `phase == running`；`prior.killStrays()`、`recoverRootOwnership("install")`（与 `install` 同）。
   - `settleReset` → `engineUpgrade.recover()`（上次中断的引擎事务先收尾）→ 清 `staging`。
   - 解包 engine tar 到 `staging`（`TarExtractor`），读 `staging/etc/dsh-app/runtime.json`：`runtimeVersion`、`abi`、`upgrade` 与 feed 一致；`checkEngineCompatibility(baseDir, raw, version, abi)` 再验 `baseId` / `os-release` / python。
   - `EngineUpgrade.activate(version, spec)`（原样复用；写 `rootfs.version`）。
   - 写 `runtime/engine.update.json`：`{schema:1, sequence, runtimeVersion, baseId, bundledVersion: <当时的 manifest.runtimeVersion>}`。
   - 清 staging，删下载包。
6. **起**：更新前是 running → `localRuntimeProvider.notifier.start()`；是 installed（没起）→ 保持不动。
7. **失败**：`EngineUpgrade` 事务保证要么旧引擎完整、要么新引擎完整（下次启动 `recover()` 续做）；显示一条失败提示，不重试到循环。

### 4.3 与 APK 更新的关系（必须一起改）

自动更新后 `rootfs.version` ≠ APK 的 `manifest.runtimeVersion`。统一规则（已实现）：

- `RuntimeInstaller.isCurrent()`：`installedVersion == manifest.runtimeVersion`，**或** `engine.update.json` 的 `runtimeVersion == installedVersion` 且 `baseId == manifest.upgrade.baseId` 且 `bundledVersion == manifest.runtimeVersion`（同一个 APK 还没换）。
- 用户装了新 APK（`manifest.runtimeVersion != bundledVersion`）→ 以 APK 自带的 runtime 为准，正常走 `install()`（它会换掉旧引擎，`engine.update.json` 清掉）；下一轮 feed 再决定是否更新。
- Flutter 侧的 `installedCurrent`（`root_gate.dart`、`runtime_setup_page.dart`、`setup_progress.dart`）统一用 `RuntimeStatus.installedCurrent`（native `runtimeCurrent` 优先，旧宿主回落到版本相等）。
- `RuntimeStatus.installedVersion` 显示的是 `rootfs.version`（已是引擎版本）；`dshVersion` / `nodeVersion` 从已装 runtime.json 读，不需要改。

## 5. 安全与边界

- **base 不变**：`baseId` 不同就拒绝。base 层（Ubuntu、Python）永远只能靠 APK。
- **路径固定**：`EngineUpgradeSpec.validate()` 已要求 `paths == ENGINE_PATHS`；`EngineUpgrade.safePath` 防符号链接逃逸。
- **不降级**：`sequence` 只接受比本地大的。
- **断电**：沿用 `EngineUpgrade` 的 `engine.prepare → engine.upgrade → engine.done` 日志与 `recover()`；`install()` 开头和启动时都会先 recover。
- **root 模式**：同 `install`，先 `killStrays()` + `recoverRootOwnership()`，再改树。
- **安全模式**：可以更新（`safeState` 不拦）。
- **存储**：下载前用 `requiredRuntimeInstallSpace([archive])` 同款估算（解压后 ×1.15）。

## 6. 要动的地方

| 文件 | 改动 |
|---|---|
| `app/lib/runtime/engine_update.dart`（新） | feed 模型、解析 / 校验、下载、状态机（Riverpod） |
| `app/lib/runtime/engine_update_policy.dart`（新） | `engineUpdateIdle(...)` 纯函数 + 单测 |
| `app/lib/runtime/runtime_bridge.dart` | `installEngineUpdate(...)` 方法通道；`RuntimeStatus` 新字段 |
| `app/android/.../runtime/RuntimeController.kt` | `installEngineUpdate` 入口（互斥、phase、错误处理与 install 同） |
| `app/android/.../runtime/RuntimeInstaller.kt` | `installEngineArchive(...)`：解包 → `checkEngineCompatibility` → `EngineUpgrade.activate` → 写记录 |
| `app/lib/ui/shell/root_gate.dart` 等 3 处 | `installedCurrent` 改用统一判定 |
| `tooling/engine_assets.py` | 生成 `engine/<abi>/update.json` 与 SHA256SUMS，归档按版本命名 |
| `services/share-worker/scripts/publish-engine.sh` | 上传 `engine/<abi>/*` 到 dl 桶并回下载核对 |
| `runtime/build-runtime.sh` | 文档写明 `RUNTIME_LAYERS=1` 的用法（不改默认） |

## 7. 取舍

- 自动更新默认开启：启动 / 回前台时节流检查 feed，后台下载，只有空闲且在前台时才安装；安装前会再判一次空闲门。
- 不限制 Wi‑Fi：归档有 sha256 与大小校验，失败只记状态、不重试到循环。
- 暂不在 UI 显示「官方 npm 最新」：feed 只发布已 rebase 补丁并验证过的版本，避免误导。
- 发布只到公开下载桶 `dl.chimneys.ai`；GitHub Release 仍只承载 APK 与 APK 清单。

移动端运行时默认裁掉可选的 LibreOffice 平台包（`rtbuild.py --prune-office`，由 `build-runtime.sh` 在 `RUNTIME_KEEP_OFFICE=0` 时传入）；引擎层归档随之更小，文档转换按需用 `npm pack` 装回。

## 8. 验证

- `(cd tooling && python3 test_engine_assets.py)`：feed 追加、版本命名、错误归档拒绝。
- `app/test/runtime/engine_update_test.dart`：feed 解析、选择、pending JSON 往返。
- `app/test/runtime/engine_update_policy_test.dart`：空闲门真值表。
- `app/android/.../EngineUpdateTest.kt`：只替换引擎路径、baseId 不匹配拒绝、记录往返与 `isCurrent` 规则。
- 真机：发布一份新引擎 feed → App 启动后下载 → 空闲时停引擎安装 → 自动重启；无新 APK 时 `rootfs.version` 变为新 `runtimeVersion`，旧会话与用户文件保留。

## 9. 自动跟上游

`tooling/engine_follow.py` 是发布前的强制门：读取 npm 最新 `@deepseek-ai/dsh`，用当前锁定版本的 `@earendil-works/pi-ai` 安装目标版本，在全新前缀上分别记录 Android 与 OHOS 补丁链；任何 hunk 冲突都会在写仓库前退出（引擎保持旧版本）。只有两个目标都成功才更新 `runtime/build-runtime.sh` 的默认版本、`runtime/patches/pins.json` 和 `runtime/locks/dsh-<version>/`。个别补丁可以放在 `runtime/patches/versions/<version>/` 按版本覆盖，避免破坏旧版本可重建性。

`.github/workflows/engine-follow.yml` 每天运行上述门禁；通过后以 `RUNTIME_LAYERS=1` 构建 arm64 引擎、跑补丁与 feed 测试、生成 feed，再发布到 `dl.chimneys.ai/engine/` 并把新的版本/补丁摘要/锁提交回默认分支。需要仓库 secrets `CLOUDFLARE_API_TOKEN` 和 `CLOUDFLARE_ACCOUNT_ID`；当前已记录 `0.3.0-rc.4`，`dsh-api-remotes` 的生成客户端包通过版本覆盖保存，source map 不再保留该补丁分支。
