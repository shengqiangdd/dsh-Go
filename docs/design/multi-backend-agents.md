# 多后端 Agent：主机与观察者

外部 Agent 的进程和会话由独立 agent-host 管理，App 通道负责观察和传递操作。Claude、Codex 与 ACP 通过适配器公开合同接入；DSH 是可选对端，自有聊天沿用原链路。

本文解释所有权与顺序约束。图片、安装、登录、费用等字段见[桥契约](bridge-contract.md)；操作入口见 [commands.js](../../runtime/bridge/dsh-go-bridge/lib/agents/commands.js)，后端能力以当前会话实际声明为准。

## 会话由主机持有

agent-host 进程持有一个 `AgentHub`，HTTP/WS 路由借用它；App 目前连的是桥插件里的同款 Hub。观察者断线只 detach，让后台回合继续；显式 close、后端结束、空闲回收或主机退出负责结束实例。owner 准入决定谁能调用主机，连接被撤销时解除该连接的观察。

`key` 定位指定后端的会话，`instanceId` 区分每次建立的 live 实例。重连先找回 live，再 attach；进程已经结束时，按该后端的公开恢复能力重开。跨后端使用交接包新建会话，第一条输入由用户确认后发送。

打开过程串行执行容量检查、回收和后端 open；关闭中的进程继续占容量，清理完成后才腾出位置。资源限额依据运行 Hub 的宿主选择，观察者使用手机或电脑不会改变它。

## 从历史接到实时事件

先订阅并缓冲事件，再读取 history，补上等待历史期间的接缝。历史最大 seq 作为水位 H；完整历史就绪后，接纳缓冲中 seq 大于 H 的事件，过滤历史重叠。无 seq 的事件保留，批次沿后端的到达顺序处理。

open/attach 的新观察者先暂存增量，通道发送含快照的成功回执后再释放增量。这样客户端先建立保留视图，再应用此订阅的后续事件。这个屏障属于快照操作；submit 的 `input.delivery` 可以早于自己的最终请求回执到达。

同一通道、同一 key 的新 attach、detach 或 close 会替换尚未完成的 attach 意图。等待 capabilities 完成和发送快照前都复核该意图；回调还核对当前 attachment，避免旧附件向新附件送帧。不同观察者各有自己的附件。

同一 key 重开后，旧回调可能仍在事件队列里，因此 Hub 接纳和发布事件、图片暂存后派发输入时，都核对当前 live 对象。对象身份用于丢弃旧实例的迟到回调。

重接返回当前保留日志。已结算的助手片段和工具输出由对应终态归并，日志按条数裁剪；客户端用快照替换保留视图。输入登记与费用状态独立保存，日志裁剪不改变这些状态。

## 输入登记先于派发

图片在登记前完成边界校验；通过后，Hub 先登记 `clientMessageId` 和内容指纹，再暂存文件、调用后端。相同 ID 和内容共享第一次调用的 promise；相同 ID 换内容报冲突，防止一次身份承载两个意图。

登记随当前 live 实例保存。`received`、`accepted`、`refused`、`unknown` 记录派发进展，生成结果由后端事件结算；用户输入的回显按 `clientMessageId` 归属。接纳回执与生成终态分开，观察者可同时看到同一份事实。

断线后通过 attach 和 submission 查询已登记结果。派发抛错时保留 unknown，交给调用方核对；重连只恢复观察，主机不自动重发，也不自动切换后端、协议或机器。新实例上的未决输入由用户核对后决定。

## 取消作用于所见回合

取消携带用户操作时看到的 `instanceId` 和 `turnToken`；前者区分实例，后者区分每次 turn.start。过期目标记 skipped，派发给后端前再核对一次，避免等待期间结束的旧回合影响新回合。同目标、同原因的并发取消共享一次结果。

取消请求先设围栏，再通知观察者。后端 confirmed 和目标自身的 turn.end 都到达后解除围栏；这两个事实可以任意先后到达。skipped 也解除围栏；unknown 或 failed 保留结果和围栏，新输入在实际派发前被拒绝。

请求、取消回执和 turn.end 分别记录，confirmed 不代写终态。后端在旧同号回合未结束时又开始同号回合，会产生归属歧义；该取消保持围栏直到会话关闭，防止不确定的结束事件释放后续输入。

## ask_dsh 分次等待

桥内的 Hub 直接借出 DSH 的 ask 端点。agent-host 的 Hub 只在打开新 agent 进程时读取 `$DSH_HOME/dsh-go/ask.json`（未设置时为 `~/.dsh/dsh-go/ask.json`）。描述可用时借出 stdio MCP 服务，转发到 DSH 桥的随机回环端口；令牌验证调用权限，稳定的 MCP key 关联外部会话。读不到就正常打开会话，不借出工具。DSH 晚启动后，新会话可发现它，已有会话不补借。DSH 会话使用宿主默认预设与策略，审批和回答问题仍在普通 DSH 会话里完成。

同一 Hub 会话的调用依次执行，并默认续用上次 DSH 会话；显式 session_id 改变后续默认值。MCP 的 wire key 在打开后端前分配，成功后绑定到返回的公开 hub key；同一 Hub 内关闭后再恢复会复用它，因此默认 DSH 会话及未完成问题的 cursor/requestId 保持连续；host 重启不保留这张内存映射。新问题先检查 running、queue 和 pendingInput；仍有工作时返回 busy，空 prompt 继续等待。桥按请求的 key 排队，不依赖 agent-host 的进程内生命周期。

一次调用默认等 150 秒，到点正常返回 still-running 并提示使用同 session_id、空 prompt 再等，DSH 回合继续执行。外部工具的等待预算与 DSH 任务生命周期分开，长任务通过多次读取取得结果，无需重发问题。

主机按 key 保留未完成问题的 sessionId、原 cursor 和 requestId。续等复用原 cursor，收回两次调用之间已经完成的回答；用本次 wait 的游标作为 throughSeq 检查 turn/end，取得终态后清记录。input-required 继续保留这次问题，等待用户处理。

真正的 MCP 取消或 HTTP 断开才进入撤回：先按原 requestId 移除排队项，找不到则取消该 DSH 会话。续等初次读取状态也属于这条取消路径；全新问题在初次状态检查中取消时不执行撤回。到达自己的等待上限走正常返回。

带 progressToken 时每 30 秒发送等待计数，任务结果仍由上述调用返回。目前 ACP 会把 MCP 配置交给 agent；原生适配的接线由适配器提供。

Pi 暂不支持 ask_dsh：pi-acp 0.0.36 不转发 mcpServers。

## 共享手机操控与插件 MCP

桥内 `AgentHub` 通过可扩展的 `mcpLenders` 在每次打开或恢复外部会话时借出附加 stdio MCP 服务，并在回合开始、结束、取消与会话关闭时驱动生命周期回调。所有借出服务均保持零 `env`（凭据改走 `0600` 临时文件参数），以兼容 Claude `< 2.1.326` 的 `argv` 投递并避免命令行泄漏令牌。

- **Android 本机 `phone` MCP**：仅在 Android 本机宿主（`DSH_GO_RUNTIME_ROOT` 非空且无 `DSH_GO_OHOS_NATIVE_LIBRARY_DIR`）启用；桌面端、鸿蒙及独立 `runtime/agent-host` 不含也不挂载该代理，安全模式移除 `bridge.json` 后自动跳过。`PhoneMcpProxy` 复用单条到原生 `PhoneBridge` 的上游连接（经 Direct `toHost` 读取 `/var/lib/dsh-app/phone/bridge.json`，优先 abstract unix socket、回退 loopback TCP + hello token），为外部会话借出 `phone-mcp-shim.js`（`trusted: true`，敏感操作与 `android_shell` 仍由原生 `SafetyGate` 兜底），完整保留 `text`/`image` 块与取消转发并每 30 秒发 `notifications/progress`。每次 `tools/call` 由桥侧强制注入 `_meta['dsh-go/phone-caller']`（`v: 1`、`sessionId: ext:<key>`、`runId`、`callId`、`runLifecycle: 1`），仅在当回合实际调用过 `phone` 工具时于 `turn.end`、`cancel` 或会话关闭发送幂等 `dsh-go/phone-run-end`（含未确认重试队列），非手机回合不消耗 `MAX_RUNS_PER_LAUNCH` 配额。手机宿主同步设置 `process.env.MCP_TOOL_TIMEOUT ??= '660000'` 以支撑 Claude CLI 的 11 分钟 `handoff`。
- **插件动态 MCP 共享**：`mountAgentHost` 通过 `getPluginMcpServers` 在每次新开或恢复会话时动态查询已启用插件注册的 stdio MCP（如插件化 Root MCP）。未装插件时零暴露，停用或卸载后新开/恢复会话立即注销，已有 live 会话不热补借。桥侧统一过滤非法项、禁用保留名（`phone`/`peers`/`dsh`/`ask_dsh`/`dsh-go`）、拒绝任何 `env` 并强锁 `trusted: false`；即使外部后端处于 `bypassPermissions`/`full-access`/`autoApprove`，高危能力的安全门控仍由原生宿主独立执行。
- **跨后端已知边界**：
  - `acp:pi`：`pi-acp 0.0.36` 不转发 `mcpServers`，暂不支持 `phone` 与插件 MCP 共享。
  - Codex：当前适配器未透传每服务 `tool_timeout_sec`，Codex CLI 默认约 60 秒单次工具超时；短操作与 `android_shell` 可用，超过 60 秒的 `handoff` 会被 Codex CLI 中断。
  - Claude：Claude CLI 会把 MCP 返回的 `image` 块送给模型，但当前适配器未将其拆出为 `tool.result.images` 描述符，App 聊天气泡暂不显示该工具结果的截图缩略图。

## Remote / Relay

暂停，之后再做。已有远程接缝保留，后续继续核对 Host 部署、watch 首快照大小和打开成功后订阅失败的处理。

## Agent 互通和群

同一台主机上的 Agent 可以互相提问，也可以进群一起做事；DSH 会话是其中一员。会话日志本身也作为流给 App 读。见 [蜂巢](agent-hive.md)。

## DSH 模型透传与委派

DSH 引擎已配置的 `llm-pi-ai` 提供商可以经 Agent 通道交给外部 Agent。桥只读提供商配置，用 DSH 凭据服务解析 `apiKeyEnv`，再以 `transport:'gateway'` 写入或刷新同名渠道；`openai-completions`、`openai-responses`、`anthropic-messages`、`google-generative-ai` 分别映射到网关的 `openai`、`responses`、`anthropic`、`gemini`，外部 Agent 无需改协议。渠道模型合并提供商配置与目录中的全部模型；同一提供商重复调用更新原渠道，不产生副本，并保留原显示名、其他模型槽位与渠道用户设置（`authHeader`、`extraEnv`、`fallbackIds`、`piProvider`）；传入 `model` 时只更新 `default` 槽位。App 把 `dsh-provider-key-missing`、`dsh-provider-unsupported`、`dsh-provider-not-found`、`dsh-provider-models-missing`、`dsh-provider-unavailable` 映射为本地化提示（列表加载与使用失败共用同一映射），其他错误保留 Host 消息。使用成功后刷新 Agent 后端与 API Key 状态，使页面立即反映新渠道；使用期间切换主机时丢弃结果，不刷新新主机，也不显示旧主机的成功或失败提示。

DSH 会话侧由 `delegate_agent` 工具选择外部后端，并通过 `ctx.subagents` 注册的外部 provider 启动 AgentHub 会话；每个后端对应一个 provider，结果取最后一条助手消息，取消或释放时关闭外部会话，启动期间取消也会关闭刚创建的会话。工具只在有外部 Agent 安装且不是子代理的 DSH 会话注册，包括桥加载时已经打开的会话；外部 Agent 安装、更新、自定义 Agent 添加、可执行路径设置或手动刷新列表完成后，会补注册到已经打开的 DSH 会话；自定义 Agent 移除后若不再有已安装 Agent，会撤下已注册的工具并清理外部子代理 provider，无已安装 Agent 时新建会话也会清理残留注册，DSH 会话销毁时也会清理注册记录。选择的 Agent 未安装时，工具错误会列出本机已安装的 Agent id，已安装但启动失败时保留原始错误。

自定义 Agent 的列表、添加和移除失败时，App 把 `bad-request`、`custom-agents-invalid`、`unknown-custom-agent` 映射为本地化提示，其他错误沿用 Agent 检测错误的统一映射。

Agent 安装成功、路径设置成功、API Key 切换/保存或自定义 Agent 添加/移除后都会刷新模型渠道缓存，避免渠道目标列表仍显示已移除或缺少新 Agent。

Agent 页面、渠道切换、指令文件保存、路径设置和 WSL 切换失败时也复用同一 Agent 错误映射；`unknown-backend` 与 `not-installed` 显示为未安装。

外部 Agent 的工具版本更新走 Agent 通道的 `update`：Hub 先探测已安装版本，再查上游最新版；已是最新就不下载，较旧才按最新版本调用同一安装器。设置页打开时用 `update-check` 显示当前版本和最新版本，并显示本次检查的相对时间，更新结束后重新检查，已是最新时显示刷新图标可手动重查，并显示最近一次成功更新（旧版本 → 新版本与相对时间，按主机保存，重启后保留）；Agent 列表和切换面板在检查发现新版本时显示“有更新”提示，列表徽标的提示显示最新/当前版本与检查时间。手动重扫在探测 CLI 版本的同时让更新检查失效并重查。列表页有可更新项时显示“更新全部（N）”，按钮带数量徽标，先列出各 Agent 的当前/最新版本，支持逐项勾选与全选/取消全选，确认按钮显示所选数量，确认后再按顺序更新并汇总成功/失败数量，未开始的更新单独提示并纳入重试，失败时列出失败 Agent 名称并可重试失败项。Host 在 `list` 顶层带 `updates:true` 表示支持；旧 Host 省略时，App 的“更新”入口回退到固定版本安装。Agent 设置页、Agent 列表和首次启动页都走这条路径，失败、未开始和“已是最新”都有独立反馈，不改变登录、渠道或权限选择。安装请求未开始时同样会给出“安装没有开始”的提示，不再误报已安装。安装、更新、批量更新、重扫/自动刷新、更新检查缓存、Agent 检测结果/known agents、主机运行限制设置、结束 Agent 会话、子代理停止、上下文压缩、指令文件读取/保存、MCP 重连/启停、路径读取/设置、WSL 切换、API Key 切换/保存/删除/返回账号、自定义 Agent 添加/移除、登录方式检查/连接/断开、账号登录、新会话默认模型/模式选择、渠道切换、Agent 选择/使用后返回或会话打开/attach 进行中切换主机时，结果只属于原主机，不会继续更新新主机或误报新主机。API Key 表单在打开时记录原主机；同主机重连使用当前连接，切换主机后保存仍发往原主机，不会写到新主机。

## 实现与验证入口

- [hub.js](../../runtime/agent-host/lib/agents/hub.js)：所有权、历史接缝、输入登记与取消；回归集中在 `runtime/tests/agent-host-{history,submission,cancel,stale-events}.test.mjs`。
- [routes.js](../../runtime/agent-host/lib/agents/routes.js)：通道附件和快照屏障；回归见 `runtime/tests/agent-host-{snapshot,channel-lifecycle}.test.mjs`。
- [dsh-ask.js](../../runtime/bridge/dsh-go-bridge/lib/agents/dsh-ask.js)：调用预算、续等和撤回；回归见 `runtime/tests/agent-host-dsh-ask.test.mjs`。字段与结果约定维护在[桥契约](bridge-contract.md)。
- [dsh-providers.js](../../runtime/bridge/dsh-go-bridge/lib/agents/dsh-providers.js)：读取 DSH 模型提供商、解析凭据并写入 AgentHub 渠道；回归见 `runtime/tests/agent-host-dsh-providers.test.mjs`。
- [dsh-delegate.js](../../runtime/bridge/dsh-go-bridge/lib/agents/dsh-delegate.js)：`delegate_agent` 工具与外部子代理 provider；回归见 `runtime/tests/agent-host-dsh-delegate.test.mjs`。
- [phone-mcp.js](../../runtime/bridge/dsh-go-bridge/lib/agents/phone-mcp.js) 与 [phone-mcp-shim.js](../../runtime/bridge/dsh-go-bridge/lib/agents/phone-mcp-shim.js)：Android 本机 `phone` MCP 共享代理与零 `env` stdio shim；[remote.js](../../runtime/bridge/dsh-go-bridge/lib/agents/remote.js) 装配 `phone` 与插件动态 MCP 借出；回归见 `runtime/tests/bridge-agent-phone-mcp.test.mjs`、`runtime/tests/bridge-agent-plugin-mcp.test.mjs` 与 `runtime/tests/agent-permissions-hive.test.mjs`。
