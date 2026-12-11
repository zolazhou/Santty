# `herdr-core` 与 `santtyd` 并存架构方案

> 状态：设计草案（2026-12-08）
> 目标：在不 Fork / 不替换 `herdr-core` 的前提下，实现 NativeAgent 与 backend Agent 的会话不中断（跨窗口关闭、跨 App 重启/崩溃/升级），并为长期移动端多端接入预留统一后端架构。

---

## 1. 背景与核心决策

### 1.1 当前痛点

目前 Santty 中的两类后台会话采用了完全不同的生命周期模型：

- **Herdr 终端（`HerdrTerminalSession`）**：托管在独立的 `herdr-core`（`hc`）守护进程中。切换 workspace、关闭窗口或退出 Santty 仅 `detach` viewer，终端内程序持续运行，重新打开后按永久 `coreID + address` 重连。
- **NativeAgent（`AgentSessionPaneController`）**：未经过任何守护进程，直接通过 `StdioLineTransport` 在 Santty 进程内拉起子进程（`agy acp --stdio`、`codex app-server --stdio`、`pi --mode rpc`）。`AgentSessionPaneController.closeHandle` 在关闭或退出时会直接调用 `cancelAllAndShutdownAdapter()` 关闭 stdin 并终止子进程；下次打开只能依赖 `session/resume` / `thread/resume` / `switch_session` 做冷恢复，**无法保活进行中的 turn、流式输出和待审批请求**。

### 1.2 架构决策

**采用“双守护进程并存 + 渐进收敛”方案：保留官方 `herdr-core`，新增独立的 `santtyd` 守护进程。**

不选择“替换或 Fork `herdr-core`”的原因：

1. **抽象域不同**：`herdr-core` 面向 PTY 终端（VT 屏幕状态、多端 `cols×rows` 仲裁、原始字节流与 credit 背压）；NativeAgent 面向非 PTY 裸 stdio + 有状态 JSON-RPC / NDJSON 事件流（结构化增量消息、工具调用 diff、双向审批请求、SQLite 历史检索）。
2. **避免生态割裂与硬分叉维护成本**：`herdr-core` 目前处于 `0.1.x` 快速演进期；保留官方 `hc` 可以继续复用 `herdr-app` / 官方 Herdr 移动端的终端与布局同步，也不必独自背负 PTY holder、服务端 VT 状态机和 `hc machine` 远程隧道的长期维护。
3. **仅加通用 pipe 原语仍不够用**：一旦支持 Mac + 移动端多端并发或断线重连，后台进程必须理解标准化的会话状态机（`AgentSessionEvent`、`seq` 增量同步、pending approval 仲裁），不能只做原始字节透传。
4. **复用现有代码资产**：`Santty/Sources/NativeAgents/` 已完整实现 `ACPAdapter`、`CodexAppServerAdapter`、`PiRPCAdapter`、`AgentThreadState` 与 `AgentThreadStore`（SQLite WAL + FTS5），协议边界清晰。

---

## 2. 总体架构与职责边界

```text
                       ┌──────────────────────────┐
                       │      Santty (macOS)      │
                       │  Terminal UI │ Agent UI  │
                       └──────┬───────┴─────┬─────┘
                              │             │
                  hc connect  │             │ Unix Socket (JSON-RPC + Event Stream)
                              ▼             ▼
                 ┌────────────────┐   ┌────────────────────────────────────┐
                 │   herdr-core   │   │              santtyd               │
                 │   (官方 hc)    │◄──┤  - Agent Runtime (ACP/Codex/Pi)    │
                 │                │   │  - Event Log (seq) + Snapshot      │
                 │ - PTY 托管     │   │  - Approval Coordinator            │
                 │ - VT 快照      │   │  - Thread SQLite Store (单一权威)  │
                 │ - OSC 7501     │   │  - Linux Remote Runtime (Phase 2)  │
                 │ - hc machine   │   │  - Mobile Gateway & HerdrBridge    │
                 │ - doc sync     │   │    (Phase 3)                       │
                 └────────────────┘   └─────────────────▲──────────────────┘
                                                        │ WebSocket / TLS (Phase 3)
                                                        │ (Tailscale / SSH / Relay)
                                          ┌─────────────┴─────────────┐
                                          │    Santty Mobile / Web    │
                                          │  (NativeAgent + Terminal) │
                                          └───────────────────────────┘
```

### 2.1 严格职责划分

| 组件 | 负责内容 | 明确不负责 |
| --- | --- | --- |
| **`herdr-core`（官方）** | 本地/远程 PTY 终端、VT 屏幕与历史快照、OSC 7501 终端内 Agent 状态、`herdr-app` 共享文档、`hc machine` 远程机器管理 | NativeAgent 协议解析、结构化聊天记录、NativeAgent 审批流 |
| **`santtyd`** | NativeAgent 进程生命周期托管、协议适配器、有序事件流与重放、多端审批仲裁、`threads.sqlite` 独占读写、离线通知触发；Phase 2 起可部署至远端 Linux 开发机托管远程 NativeAgent；Phase 3 起作为移动端统一网关（按需通过 `hc connect` 桥接 `herdr-core` 终端） | 在 Phase 1–3 重写 PTY / VT 引擎；直接修改 `herdr-core` 内部状态文件 |
| **Santty 桌面端 UI** | 窗口/分屏/标签布局、Timeline 渲染、Composer 输入、聚焦与快捷键；作为 `herdr-core` 和 `santtyd` 的薄客户端 | 直接持有 backend Agent 子进程；直写 `threads.sqlite` |
| **Santty 移动端（远期）** | 仅对接 `santtyd` 一套协议：查看/续接 NativeAgent 会话、审批工具调用、接收推送；按需通过 `santtyd` 桥接查看/操作终端 | 直接管理多种协议和零散连接 |

---

## 3. 核心设计：`santtyd` 如何保证会话不中断

### 3.1 下沉整个 Adapter 层，而非透传 raw pipe

`santtyd` 内部托管每个活跃会话的完整后端链路：

```text
Backend CLI (agy / codex / pi)
    ▲  ▼  裸 stdin/stdout/stderr Pipe (StdioLineTransport)
Protocol Adapter (ACPAdapter / CodexAppServerAdapter / PiRPCAdapter)
    ▲  ▼  标准化 AgentSessionEvent
SessionRuntime (状态机 + 内存/WAL 事件环 + Pending Approvals + 持久化)
    ▲  ▼  多客户端订阅广播 (带单调递增 seq)
Client Connections (Santty macOS / Mobile / CLI)
```

这样彻底解决 4 个仅靠 pipe 保活无法解决的问题：

1. **协议握手唯一性**：`initialize`、`session/new` / `session/resume`、`JSON-RPC id` 分配只在 `santtyd` 与 backend 之间发生一次，多端 attach 或重连不会打乱协议状态。
2. **断线无损续传**：每条标准化 `AgentSessionEvent` 在 `santtyd` 内分配单调递增序号 `seq`。UI 断开后重连只需发送 `session.subscribe(threadID, afterSeq)`，即可精确补齐断开期间的文本 delta、thinking、tool call 进度与状态变化。
3. **审批挂起与多端互斥**：当 backend 发出 `approvalRequested`（JSON-RPC server request）时，`santtyd` 保持挂起等待，不因 UI 断开而取消或超时误拒；任意已认证客户端（Mac 或手机）提交决策后，`santtyd` 幂等回复 backend，并向所有订阅端广播 `approvalResolved`。
4. **后台通知不依赖 GUI 存活**：`santtyd` 检测到 `waitingApproval`、`turnCompleted`、`turnFailed` 时，即使 Santty 桌面窗口已关闭，仍可发出系统通知或（Phase 3）移动端推送。

### 3.2 会话实体与生命周期语义

明确区分两个概念：

- **`Thread`（持久会话）**：以 `UUID` 标识，对应 `threads.sqlite` 中的一条对话历史及其各 provider 的 `nativeSessionID` 绑定。
- **`RuntimeSession`（运行态实例）**：`santtyd` 中为某个 `threadID` 维护的活跃 backend 进程与状态机。

对应的操作语义必须与终端的 `PaneCloseIntent` 对齐：

| 用户行为 | Santty 对 `santtyd` 的动作 | backend Agent 进程结果 |
| --- | --- | --- |
| 切换 Tab / 切换 Workspace / 隐藏侧边栏 | 保持或暂停渲染，不断开运行态 | **继续运行** |
| 关闭 Santty 窗口 / 退出 App / Sparkle 升级重启 / App 崩溃 | 仅 `unsubscribe`（`.detach`） | **继续运行**，事件持续落库 |
| 显式关闭 Agent Pane（空闲态） | `unsubscribe`（`.detach`），可由 `/sessions` 随时找回；若超过空闲 TTL 由 daemon 优雅回收子进程 | 历史保留，不丢失 |
| 显式关闭 Agent Pane（运行中） | 交互确认：**后台继续运行（Detach）** 或 **中止当前 Turn 并关闭（Cancel + Stop）** | 按用户选择执行，绝不静默丢弃运行中任务 |
| 显式点击 Stop Turn（`/stop`） | `turn.cancel` | 中止当前 turn，保留会话 |
| 显式删除 Thread | `session.stop` + `thread.delete` | 终止进程并删除记录 |

### 3.3 单一持久化权威（SQLite 与托管附件）

为避免 Santty App 与 `santtyd` 双写 `~/.santty/threads/threads.sqlite` 及同目录下的 `attachments/` 造成锁冲突、引用计数失步或状态分叉：

- **由 `santtyd` 独占打开并读写 `threads.sqlite` 与 `AgentImageAttachmentStore` 托管目录**（继续沿用 `WAL` + `FTS5` + `0700/0600` 权限，以及删除线程时的孤儿附件引用计数清理）。
- 在现有表结构（`threads`、`provider_bindings`、`turns`、`threads_fts`）上，通过 `PRAGMA user_version = 2` 增加：
  - `session_events(thread_id, epoch, seq, event_json, created_at)`：保留最近窗口内的结构化增量事件（支持按 `afterSeq` 精确补发；turn 完成持久化到 `turns` 后可按条数/容量安全裁剪旧事件）。
  - `runtime_state(thread_id, state_json, updated_at)`（可选）：记录异常退出前的未完成 turn 标记，便于 daemon 自身重启后向客户端展示明确的中断提示而非假死。
- Santty App 内的 `/sessions` 搜索、历史加载、删除全部改为通过 `santtyd` RPC 查询（本地 Unix socket 延迟在亚毫秒级，不影响列表体感）。

---

## 4. 通信协议草案（本地 & 移动端复用同一语义）

### 4.1 传输层

- **Phase 1（本机）**：Unix Domain Socket，路径为 `~/.santty/run/santtyd.sock`（支持 `SANTTY_HOME` / `SANTTY_DAEMON_SOCKET` 覆盖，目录 `0700`，socket `0600`），使用 NDJSON（LF 分隔 JSON-RPC 2.0）。
- **Phase 2（远端 Linux 开发机）**：复用同一套 NDJSON Unix Socket 协议，通过 SSH Unix Socket 转发（`ssh -L` / `stdio` 代理）直连远端主机上的 `~/.santty/run/santtyd.sock`，零公网端口暴露。
- **Phase 3（移动端）**：在同一套 JSON-RPC 方法与事件模型上挂接 WebSocket 传输层（优先运行在 Tailscale / WireGuard / SSH 隧道之上，并强制 Bearer Token / 设备配对鉴权）。

### 4.2 核心 RPC 方法

| 分类 | 方法 | 说明 |
| --- | --- | --- |
| 握手与健康 | `daemon.hello` | 返回 `daemonID`（每次启动或持久化身份）、`protocolVersion`、`binaryVersion`、`capabilities` |
| 握手与健康 | `daemon.drain` | 进入 draining 模式：不再接受新进程接管，全部会话空闲后自动退出（用于平滑升级） |
| 线程列表与历史 | `thread.list` | 对应现有 `AgentThreadStore.listSummaries`（目录过滤 + FTS 搜索） |
| 线程列表与历史 | `thread.get` | 返回完整 `PersistedAgentThread` 及当前是否已有活跃 `RuntimeSession` |
| 线程列表与历史 | `thread.delete` | 停止关联运行态并删除持久化数据 |
| 运行态控制 | `session.list` | 列出所有运行中 / 等待审批 / 空闲保活的 `RuntimeSession` 摘要（用于 Agents 总览与移动端 Inbox） |
| 运行态控制 | `session.ensure` | 为指定 `threadID` 确保运行态就绪（已存活直接复用；未存活则按 `providerID`/`cwd`/`resumeSessionID` 启动） |
| 运行态控制 | `session.subscribe` | 参数 `{ threadID, afterSeq?, epoch? }`：返回 `{ epoch, latestSeq, snapshot? }` 并开始推送增量事件。若 `afterSeq` 有效则补发缺失事件；若已超出事件保留窗口则返回完整 `AgentThreadSnapshot`（`resync`） |
| 运行态控制 | `session.unsubscribe` | 取消订阅（不停止会话） |
| 对话交互 | `turn.send` | 参数 `{ threadID, clientTurnID, text, attachments, delivery }`；**按 `clientTurnID` 幂等去重**，防止弱网重试发送重复 prompt |
| 对话交互 | `turn.cancel` | 中止当前运行中的 turn |
| 对话交互 | `approval.respond` | 参数 `{ threadID, requestID, decision }`；幂等处理，已被其他端处理的请求返回明确状态（`already_resolved`） |
| 配置变更 | `session.setModel` | 切换模型与 reasoning effort，向所有订阅端广播 `modelChanged` |
| 配置变更 | `session.setPermissionMode` | 切换权限模式并广播 |
| 配置变更 | `session.switchProvider` | 空闲态切换 provider，并在 daemon 侧生成 handoff 标记与持久化 |
| 生命周期 | `session.stop` | 显式停止某个 `threadID` 的 backend 进程 |

### 4.3 事件推送包络

```json
{
  "jsonrpc": "2.0",
  "method": "session.event",
  "params": {
    "threadID": "550E8400-E29B-41D4-A716-446655440000",
    "epoch": 3,
    "seq": 142,
    "event": {
      "type": "textDelta",
      "turnID": "turn-1",
      "itemID": "msg-1",
      "delta": "已修改完成..."
    }
  }
}
```

- `epoch`：标识 `RuntimeSession` 的运行代次（进程重启或重连冷恢复后递增），防止客户端把旧代次 `seq` 误用于新代次。
- `heartbeat`：定期保活帧，便于移动端快速感知断网并触发重连。

### 4.4 `SavedWorkspace`（v10）兼容策略

现有 `SavedWorkspace.AgentSession`（见 `Santty/Sources/Workspace/Model/SavedWorkspace.swift`）已包含：

```swift
struct AgentSession: Codable, Sendable, Equatable {
    var providerID: String
    var threadID: UUID? = nil
    var sessionID: String? = nil
    var modelID: String? = nil
    var reasoningEffort: String? = nil
    var permissionMode: String? = nil
}
```

- **Phase 1 无需升级 workspace schema 版本（保持 v10）**：重开 Santty 时直接拿已保存的 `threadID` 调 `session.ensure` + `session.subscribe` 即可无缝接回仍在运行中的 `RuntimeSession`；若 `santtyd` 重启过或该 session 已空闲回收，daemon 自动结合 `threads.sqlite` 与 `sessionID` 做冷恢复。
- 未来支持远端 `santtyd` 节点时，再以可选字段扩展远端 host/daemon 绑定并保持 v10 解析向后兼容（或按既定策略做显式版本校验）。

---

## 5. `santtyd` 生命周期、升级与资源治理

### 5.1 打包与启动

- 参照现有 `SanttyCLI` 的打包方式（`Project.swift` 中拷贝到 `Santty.app/Contents/Helpers/santty`），将 `santtyd` 嵌入 `Santty.app/Contents/Helpers/santtyd`。
- **按需拉起 + 脱离父进程组**：
  - Santty 启动或打开第一个 NativeAgent pane 时，先尝试连接 `santtyd.sock` 并调用 `daemon.hello`。
  - 若连接失败，通过 `posix_spawn` + `POSIX_SPAWN_SETSID`（或 `launchd` 用户级 job）拉起独立的 `santtyd` 进程，使其不随 Santty App 退出而收到 `SIGHUP`/`SIGTERM`。
  - `santtyd` 启动时对 `santtyd.lock` 加 `flock` 单实例锁，确保并发启动不会拉起多个 daemon。

### 5.2 Sparkle 更新与版本演进（不杀活跃任务）

- **协议兼容的常规更新**：新版 Santty 连上旧版 `santtyd` 时，只要 `protocolVersion` 兼容，**直接继续使用旧 daemon，不中断正在执行的 turn**；可向旧 daemon 标记 `restartWhenIdle`，待所有会话空闲且无活跃 turn 时自动退出，下次请求自动拉起新版 `santtyd`。
- **破坏性协议更新**：若 `protocolVersion` 不兼容，UI 展示明确状态提示（显示当前仍有 N 个活跃 Agent 任务），待用户确认或任务完成后再重启 daemon，绝不静默强杀运行中的 Agent。

### 5.3 空闲回收与内存控制

- 无任何订阅客户端且处于空闲态超过配置时长（如默认 30 分钟）的 `RuntimeSession`，`santtyd` 优雅关闭其底层 backend 子进程，释放内存，但保留 `threads.sqlite` 与 `nativeSessionID`。
- 有活跃 turn 或 pending approval 的会话**永不触发空闲回收**。
- 内存事件环按单会话上限裁剪（如最近 4,096 条事件或 8 MiB），超窗客户端自动走 snapshot resync。

---

## 6. 技术栈选择与跨平台演进（macOS + Linux 统一 Swift 代码库）

### 6.1 全程单一 Swift 代码库 + Local Swift Package

借助 Swift 6.x 的 **Static Linux SDK（基于 `musl`）** 与跨平台 **`swift-foundation`**，`santtyd` 可以**一套 Swift 代码同时交付 macOS 与 Linux 远端静态单二进制**，无需为了 Linux 重写 `ACPAdapter`、`CodexAppServerAdapter`、`PiRPCAdapter` 三套协议适配层：

- **仓库组织（Local SwiftPM 包）**：将共享运行时与 daemon 抽成仓库内独立 Swift Package（如 `Packages/SanttyAgentRuntime/`），包含：
  - `CSQLite`（C target，内嵌 SQLite amalgamation 并开启 `-DSQLITE_ENABLE_FTS5`，避免依赖宿主机 `libsqlite3`，并确保可静态编入 `musl` 二进制）；
  - `SanttyAgentRuntime`（跨平台库：协议模型、`AgentSessionEvent`、`ACPAdapter`/`CodexAppServerAdapter`/`PiRPCAdapter`、`JSONRPCClient`、`StdioLineTransport`、`AgentThreadStore`、`AgentImageAttachmentStore`、`RuntimeSession`）；
  - `santtyd`（可执行 target，提供 Unix Socket / WebSocket JSON-RPC 服务）。
- **双轨构建方式**：
  - **macOS App 集成**：`Project.swift` 通过 `.local(path: "Packages/SanttyAgentRuntime")` 引入（与现有 `SwiftTerm` 相同），将 `santtyd` 编入 `Santty.app/Contents/Helpers/santtyd`。
  - **Linux 远端二进制**：在 macOS 本机使用 `swiftly` 管理的匹配版本开源 Swift 工具链 + 官方 Static Linux SDK 直接交叉编译零依赖单二进制（目标机无需安装 Swift 或特定 `glibc`）：
    ```bash
    swift build -c release --swift-sdk x86_64-swift-linux-musl
    swift build -c release --swift-sdk aarch64-swift-linux-musl
    ```

### 6.2 现有代码的跨 Linux 依赖清理清单

当前 `Santty/Sources/NativeAgents/` 的核心协议与状态机层已基本纯 `Foundation`，剥离 Apple 专有依赖的改动面很小：

| 现有文件 | Apple 专有依赖 | 跨平台替代方案 |
| --- | --- | --- |
| `StdioLineTransport.swift`、`NativeAgentProvider.swift` | `Darwin`（`read`/`kill`/`lstat`/`realpath`） | 条件编译 `#if canImport(Darwin) / #elseif canImport(Glibc) / #elseif canImport(Musl)`；子进程管理可按需演进至官方跨平台 `swift-subprocess` |
| `AgentProviderAdapter.swift` | `UniformTypeIdentifiers`（仅用于按扩展名识别图片与 MIME） | 替换为纯 Swift 扩展名到 MIME 的轻量映射表 |
| `AgentImageAttachmentStore.swift`、`AgentThreadStore.swift` | `CryptoKit`、`OSLog` | `CryptoKit` 换 `swift-crypto`（或纯 Swift SHA-256）；`OSLog` 换 `swift-log` |
| `SQLiteDatabase.swift` | 系统模块 `SQLite3` | 切换至包内 `CSQLite` C target（统一开启 FTS5，天然支持静态链接） |
| `WorkspaceFileIndex.swift`（`CoreServices`）、`NativeAgentSettingsStore.swift`（`Combine`）、`BrandIcon` | 桌面 App / UI 专有 | 留在 `Santty` macOS App 层，不进入 `SanttyAgentRuntime` |

### 6.3 Static Linux SDK 运维注意事项

- **工具链版本锁定**：Static Linux SDK 与 Swift 编译器小版本强绑定，需通过 `swiftly` 和构建脚本固定开源工具链与 SDK bundle 版本，不混用 Xcode 内置 toolchain。
- **`musl` 静态构建约束**：所有引入的 C target 需兼容 `musl`（SQLite amalgamation 兼容良好），避免引入依赖 `glibc` 专有扩展的第三方 C 库；网络请求/连接池（如 `swift-nio` / `Hummingbird`）显式配置超时以规避 `musl` 下 DNS 查询的阻塞差异。
- **体积与回退保留**：静态单二进制体积约 20–40 MB（含 Swift runtime、Foundation、NIO、SQLite），对开发机/服务器部署可接受；同时因为 Wire 协议独立于语言，未来如确有极低体积诉求，仍可无痛替换服务端实现。

---

## 7. 移动端接入设计（Phase 3 细化）

### 7.1 为什么由 `santtyd` 做移动端统一入口

移动端直接连 `santtyd` 一条连接即可获得完整体验，无需同时维护多套客户端 SDK：

1. **NativeAgent 原生体验（由 `santtyd` 直接提供）**
   - 手机端直接消费结构化 `AgentSessionEvent`（Markdown、折叠 Tool Call、文件 Diff、审批按钮），比在小屏幕上操作 TUI 终端体验好得多。
   - 多端状态实时一致：手机上批准命令，Mac 端审批面板立即消失；Mac 端发出的对话，手机端同步实时流式呈现。
   - 离线唤醒：`santtyd` 在 `waitingApproval` / `turnCompleted` / `turnFailed` 时触发推送通知（APNs / Webhook / 自建 push relay）。
2. **Terminal 终端能力（由 `santtyd` 内部桥接 `herdr-core`）**
   - `santtyd` 内置 `HerdrBridge`，复用与桌面端相同的 `hc connect` 协议连接本机 `herdr-core`。
   - 对移动端暴露统一的 `terminal.list` / `terminal.attach`（默认 `observe: true`，显式进入交互才申请输入与尺寸控制）/ `agents.inbox`（聚合 `herdr-core` 的 OSC 7501 终端 Agent 与 `santtyd` 的 NativeAgent）。
   - 这样移动端既能看终端，也能用 NativeAgent，且**依然无需 Fork `herdr-core`**。

### 7.2 跨设备附件与路径隔离

- **现状（已实现本地图片托管）**：当前代码已通过 `AgentImageAttachmentStore`（`Packages/SanttyAgentRuntime/Sources/SanttyAgentRuntime/History/AgentImageAttachmentStore.swift`）实现图片附件的内容寻址本地托管——用户附加或内联引用的图片会被原子归档至 `~/.santty/threads/attachments/<sha256-prefix>.<ext>`（`0700/0600` 权限、单文件上限 25 MiB），并由 `AgentThreadStore` 在删除线程时基于引用计数自动清理孤儿文件。
- **Phase 1 迁移**：`AgentImageAttachmentStore` 随 `AgentThreadStore` 一并迁入 `santtyd` 独占管理，由 daemon 负责归档与孤儿清理。
- **Phase 2 / Phase 3 跨设备补齐**：
  - 目前 `turns.user_images_json` 仍保存指向 `attachments/` 的本机绝对路径，且非图片文件附件（`nonImageAttachments`）仍直接引用原始工作区/本机路径。
  - 面向远端 Linux Workspace（Phase 2）与移动端（Phase 3）接入时，直接复用现有 `AgentImageAttachmentStore` 内容寻址存储：在协议层用稳定的内容 ID（如 `attachmentID = "<digest>.<ext>"`，由对应主机上的 `santtyd` 解析回托管目录路径）替代裸本机路径，并在 `santtyd` 上暴露 `attachment.upload` / `attachment.get`（按需扩展至非图片附件），使客户端无需依赖远端文件系统路径即可上传与预览附件。

### 7.3 安全边界

- **Phase 1 默认仅监听本地 Unix Socket**，不开放任何网络端口。
- **Phase 2 远端 Linux 接入复用 SSH 隧道 / Unix Socket 转发**，远端 `santtyd` 同样仅监听本机 `0700/0600` Unix Socket，不监听公网端口。
- **Phase 3 移动端远程监听默认关闭**，需用户在 `Settings → Agents / Remote` 显式开启。
- 网络接入优先推荐 **Tailscale / WireGuard / SSH 隧道**，不要求把明文服务暴露到公网；传输层强制认证，诊断导出继续遵守 Santty 既有原则，不包含 token、环境变量、原始命令与对话正文。

---

## 8. 分阶段实施路线图与验收标准

### Phase 0：进程内解耦（已完成）

- **改动**：
  1. 将 `Santty/Sources/NativeAgents/` 拆分为清晰的两层：跨平台 Local Swift Package `Packages/SanttyAgentRuntime/`（按 6.2 清单剥离 `AppKit`/`UniformTypeIdentifiers`/`OSLog`/`CryptoKit`/系统 `SQLite3` 等 Apple 专有依赖）与 `NativeAgentsUI`（保留在 macOS App target 中的 AppKit 视图、FSEvents 文件索引与设置绑定）。
  2. 为 `AgentSessionEvent`、`AgentThreadSnapshot` 补齐 `Codable` 与版本化序列化测试。
  3. 引入 `AgentSessionService` 抽象接口，`AgentSessionPaneController` 不再直接构造和持有 `AgentProviderAdapter`。
  4. 引入进程内 `InProcessAgentSessionManager`：App 运行期内切换 workspace、关闭窗口仅 `.detach`，不再误杀正在运行的 Agent。
- **验收**：
  - 现有全部单元测试通过；
  - `Packages/SanttyAgentRuntime/` 可通过 `swift test` 独立构建测试（为后续 Linux 交叉编译打好基础）；
  - 关闭含运行中 NativeAgent 的窗口（不退出 App）再重开，对话流继续进行不中断。

### Phase 1：本地 `santtyd` 落地与 `~/.santty/` 统一状态目录（已完成）

- **改动**：
  1. 在 `Packages/SanttyAgentRuntime/` 中新增 `santtyd` 可执行 target，并在 `Project.swift` 打包进 `Contents/Helpers/santtyd`。
  2. 实现 `santtyd` 核心：单实例锁、Unix Socket JSON-RPC 服务、`RuntimeSession` 管理器、`seq` 事件缓冲、Pending Approval 托管、`AgentThreadStore` v2（新增 `session_events`）。
  3. 在 Santty App 中实现 `SanttyDaemonClient` 对接 `AgentSessionService`（含自动拉起、断线重连、`afterSeq` 增量补发与 snapshot resync）。
  4. 完善 Pane 关闭策略（空闲 detach / 运行中让用户选择后台运行或中止）与 Settings 中的 daemon 状态/诊断展示。
- **验收**：
  1. 发起长耗时 Agent turn（含连续 tool call），在执行中途 `kill -9` 杀掉 Santty GUI 进程并重新启动：重开后自动接回同一会话，断开期间产生的全部输出与 tool call 完整补齐，不重复执行 prompt。
  2. 在 Santty 退出期间触发工具审批请求：重开 Santty 后审批面板自动出现，点击允许后 turn 正常继续至完成。
  3. 同时打开两个视图/客户端订阅同一 `threadID`：一边发消息或审批，另一边实时同步且无重复提交。
  4. `herdr-core` 终端功能、共享工作区同步与既有测试全部不受影响。

### Phase 2：Linux 交叉编译与远端 Workspace NativeAgent（当前下一阶段）

- **改动**：
  1. **静态 Linux `santtyd` 构建链**：在 `Packages/SanttyAgentRuntime/` 补齐内嵌 SQLite amalgamation C target（`CSQLite`，开启 FTS5，兼容 `musl`），编写可复现的交叉编译脚本（基于 `swiftly` + Swift Static Linux SDK）产出 `x86_64` / `aarch64` 零依赖单文件 `santtyd`。
  2. **远端 `santtyd` 部署与 SSH 传输层**：复用现有 `hc machine` profile 的 SSH 目标信息，在 Mac 端通过 SSH Unix Socket 转发（或 `santtyd` 远端启动/探测）连接远端 Linux 主机上的 `~/.santty/run/santtyd.sock`，不开放任何公网端口，支持断线自动重连与 `afterSeq` 增量补发。
  3. **放开远端 Workspace 的 NativeAgent 支持**：解除 `SavedWorkspace` / `WorkspaceViewController` 中对远端 workspace 创建 Agent Pane 的限制；将每个远端 workspace（按 `coreID` / machine profile）路由到对应的远端 `SanttyDaemonClient` 实例；确保远端 Agent 的工作目录、文件补全、Git diff、技能发现全部在远端执行，绝不落回 Mac 本地文件系统检查。
  4. **跨主机图片附件上传/拉取**：补齐 `attachment.upload` / `attachment.get` 与 `attachmentID` 协议，使在 Mac 上拖拽/粘贴到远端 Agent Pane 的图片能安全归档到远端 `~/.santty/threads/attachments/` 并在 Mac 端缩略图/灯箱正常预览。
  5. **统一 Agents 面板聚合远端会话**：将各已连接远端 `santtyd` 的运行中/待审批会话按主机身份（`coreID` / machine）隔离聚合进 Agents 面板。
- **验收**：
  1. 在 macOS 上单条命令交叉编译出可在 Ubuntu/Debian/Alpine（`x86_64` 与 `aarch64`）无依赖直接运行的 `santtyd` 二进制并通过 Linux 侧测试。
  2. 在 Santty 远端 Workspace 中打开 NativeAgent Pane（Codex / Claude Code / Pi / ACP 等装在远端 Linux 上的 Agent），正常对话、看 diff、审批工具调用，且 Mac 断网/重启 Santty 后重连无缝接续远端正在执行的 turn。
  3. 远端 workspace 的 cwd / 文件索引 / 附件严格隔离，不触碰 Mac 本地文件系统，也不泄露 Mac 本地 CLI 控制 socket 到远端进程。

### Phase 3：移动端接入与统一 Inbox

- **改动**：
  1. 为 `santtyd` 增加 WebSocket 远程接入层与设备配对鉴权（可选 `launchd` / `systemd --user` 常驻）。
  2. 实现离线通知通道（`waitingApproval` / `turnCompleted` / `turnFailed`）。
  3. 增加 `HerdrBridge`，将 `herdr-core` 终端列表、PTY 流与 OSC 7501 状态统一汇总至 `santtyd` 协议，供移动端统一消费。
  4. 实现移动端客户端（PWA / 原生 iOS），并在此阶段按真实痛点再评估是否需要替换终端引擎。
- **验收**：
  - 手机端通过 Tailscale 或 SSH 隧道连接本机或远端 Linux 上运行的 `santtyd`：能查看正在进行的 NativeAgent 会话、实时看流式输出、远程审批工具调用、发起新 turn，并在需要时切到 `herdr-core` 终端视图。

---

## 9. 关键未决项（进入 Phase 1 前需确认）

1. **关闭正在运行的 Agent Pane 时的默认行为**：默认仅 `detach`（在 Agents 列表/面板显示“后台运行中”状态）还是弹出确认选择“后台保持 / 立即停止”？
2. **多 Pane 绑定同一个 `threadID` 是否允许**：`santtyd` 协议天然支持多端订阅；桌面端侧需要决定是在两个 pane 同时展示同步视图，还是聚焦跳转到已有 pane。
3. **统一 Agents 面板的呈现**：现有 `AgentsPaneController`（`Santty/Sources/Agents/`）仅展示 `herdr-core` 的 OSC 7501 终端 Agent；Phase 1 落地后，建议将 `santtyd` 的 NativeAgent 活跃会话与待审批状态一并聚合进 Agents 面板，成为桌面端与移动端共同的统一 Inbox 模型。
4. **`santtyd` 启动模式**：优先选“随 Santty 按需 detached 启动（零系统配置侵入）”，还是提供可选的 `launchd` User Agent（支持 Mac 开机即运行、无须先开 Santty 即可用手机连入）？两者可共存：默认按需启动，开启“允许移动端访问”时再引导注册 LaunchAgent。
