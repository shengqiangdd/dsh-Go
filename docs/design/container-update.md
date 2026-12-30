# 容器（base + engine）手动更新

引擎层自动更新只替换 `ENGINE_PATHS`，base 层（Ubuntu、Python 与用户 apt/pip 包）仍由 APK 提供。本通道让用户不必换 APK 就能把整个容器换成新的 base + engine：**手动检查、明确确认、空闲时安装**。它不自动运行，因为替换 base 会丢弃 `/root` 以外的系统软件。

状态：已实现（Android 本机引擎）。

## 1. 保留与不保留

- **保留**：`/root` 下的对话、工作区、`DSH_HOME`、插件与设置（由 `activateRootfs` 的 `home.carry` 搬过去）。
- **不保留**：`/root` 以外的 apt/pip 包、系统配置改动、手工装到 `/usr` 或 `/opt` 的工具。确认框会明确写出。
- **不保留旧引擎**：新容器自带匹配的 engine 层；`engine.update.json` 被清掉。
- **新 APK 优先**：记录写入 `runtime/container.update.json`，其中 `bundledVersion` 是安装时的 APK runtimeVersion。换 APK 后该记录不再描述当前 APK，`RuntimeInstaller.isCurrent()` 回到 APK 自带 runtime，正常重装。
- **包列表备份**：替换前把旧树的 apt 已安装包（`/var/lib/dpkg/status`）与 pip 的 `dist-info` 名单写到旧 `/root/.dsh/container-backup/{apt,pip}-packages.txt`，随 `/root` 保留，方便更新后重装；不保存版本锁。
- **可回滚**：更新后旧 base/engine 留在 `runtime/rootfs.old`（不含 `/root`），`container.previous.json` 记录旧版本、旧 baseId、旧 container/engine 记录。回滚把**当前** `/root` 搬进旧树，不恢复更新前的 `/root`（避免丢掉更新后新增的对话/文件）；回滚后清掉回滚记录，旧系统软件需要重装。

## 2. 清单与发布

稳定通道：`https://dl.chimneys.ai/container/<abi>/update.json`；测试通道：`https://dl.chimneys.ai/container/<abi>/beta/update.json`。两者共用 `container/<abi>/` 下的归档目录。schema 1：

```json
{
  "schema": 1,
  "abi": "arm64-v8a",
  "offers": [
    {
      "sequence": 4,
      "runtimeVersion": "r18-dsh0.3.1-node24.22.3-ubuntu24.04.5-<hash>",
      "dshVersion": "0.3.1",
      "nodeVersion": "24.22.3",
      "baseId": "<新 base 的 64 hex>",
      "ubuntuVersion": "24.04.5",
      "notes": "",
      "base": {"name": "base-arm64-v8a-<runtimeVersion>.tar.xz", "size": 1, "sha256": "<64 hex>"},
      "engine": {"name": "engine-arm64-v8a-<runtimeVersion>.tar.xz", "size": 1, "sha256": "<64 hex>"}
    }
  ]
}
```

- `sequence` 单调递增，是唯一可比较的序号；`runtimeVersion` 是内容哈希。
- 与 engine feed 不同，容器 offer 的 `baseId` 可以不同于本机旧 baseId；客户端按 ABI 和 `sequence` 选择，跳过当前已安装的 `runtimeVersion`。
- 客户端保存 `container_update_channel`（`stable`/`beta`）和 `container_update_feed_url` 调试覆盖；可用 feed 里的所有未安装 offer 会在「选择容器版本」里列出，默认选 sequence 最大的。
- 生成：`python3 tooling/container_assets.py --manifest ... --base ... --engine ... --out container/<abi>/update.json`。它复制两个归档到带版本的名字并写 `SHA256SUMS`。
- 发布：`services/share-worker/scripts/publish-container.sh <container 目录>`（内部复用 `publish-engine.sh --kind container`，沿用同一 R2 桶、dry-run、回下载校验与「feed 只向前」检查）。

## 3. 客户端流程

1. 本机引擎页 →「运行时」→ **检查容器更新**（`ContainerUpdateController.check`）。GET feed；取 `sequence > 本地记录` 且不等于已安装版本的 offer。
2. 显示可用版本；用户点更新后弹出确认框，说明保留 `/root`、清掉 `/root` 外系统软件。
3. 下载 base 与 engine 到 `filesDir/../runtime-container/`，逐个校验大小与 sha256。
4. 再次检查空闲门（复用 `engineUpdateIdle`：无运行中会话、无长时后台任务、无手机操控任务、无 root 维护、前台）。不空闲就提示先结束对话。
5. 停引擎（`EngineControl.stopAndWait`），调用原生 `installContainerUpdate(basePath, enginePath, runtimeVersion, sequence)`。
6. 原生：`killStrays()` + `recoverRootOwnership("install")` → `settleReset` → `EngineUpgrade.recover()` → 解包 base + engine 到 `staging` → 校验新树自己的 `runtime.json`/`baseCompatibility`/`os-release`/Python（`checkLayeredFirstInstall`）→ `activateRootfs`（搬 `/root`、写 `rootfs.version`）→ 清 engine 记录、写 `container.update.json`。
7. 原来在运行则重新启动；失败保留旧容器并显示错误。
8. 更新成功后「回滚到上一个容器」可用（`status.containerRollbackAvailable`）；确认后停引擎、调用原生 `rollbackContainerUpdate`，把当前 `/root` 搬回 `rootfs.old`，恢复旧版本和旧更新记录，清掉回滚状态。

## 4. 启动配置边界

APK 的 `manifest.launch`（proot argv/env、direct/tawcroot 配置）仍来自 APK；容器更新只替换 rootfs 内容。因此容器 feed 只应发布与当前启动布局兼容的 schema-2 构建（同一套路径/入口）。`rootfs/etc/dsh-app/runtime.json` 会被校验，但它不含 launch 段；发布前用 `RUNTIME_LAYERS=1 runtime/build-runtime.sh` 的完整产物生成 feed。

引擎层自动更新仍可在容器更新后继续：`RuntimeStatus.baseId` 与 `engineUpdateIsCurrent` 使用已安装 rootfs 的 `upgrade.baseId`（存在容器记录时），feed 会匹配新 base。

## 5. 验证

- `app/test/runtime/container_update_test.dart`：feed 解析、选择、允许换 base、跳过已安装版本。
- `app/android/.../ContainerUpdateTest.kt`：替换 base、保留 `/root`、旧 apt 标记消失、版本/记录/`isCurrent`、错误版本拒绝且旧树完好。
- `ContainerUpdateTest.kt` 同时覆盖 apt 列表备份、`rootfs.old` 保留与回滚（当前 `/root` 保留、旧 base 恢复、回滚状态清除）。
- `tooling/test_container_assets.py`：feed 追加、双归档、版本命名、错误归档拒绝。
- 发布 dry-run 与本地桶回下载校验（`DL_LOCAL_ROOT`）。
