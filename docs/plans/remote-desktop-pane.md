# Santty 远程桌面 Pane 实现计划

**状态**　待实现。基线为 Santty `d8b2f6c`、t3os `0.0.8-alpha`（`d40d76f`）。目标平台为 macOS 桌面端。文中的新文件名和交互均为设计建议，下一会话先对照最新代码核实。

**用户故事**　在 Santty 打开远程 Herdr 工作区，左边让 Agent 启动可见的 Chrome，右边打开 **Remote Desktop**，选中对应屏幕，观察操作。需要人工登录时，用户显式接管键鼠，完成后交回。关闭右侧 Pane 后，Agent、终端、浏览器和远程桌面继续运行。

**首个可交付结果**　在同一窗口内看到真实远程画面，默认只读，支持主动接管和交回，断线后安全重选，重启 Santty 后保留分屏。只拉起 macOS「屏幕共享」可用于排障，不能作为内嵌 Pane 的验收结果。

## 1. 接手入口

先读仓库根目录 `AGENTS.md`、[Herdr 工作区](../herdr.md)、[工作区](../workspaces.md)、[Agent](../agents.md)、[双守护进程设计](santtyd-herdr-coexistence.md)。在这台开发 Mac 上，t3os 源码位于 `~/t3os`。按下列顺序查实际契约，行号随版本变化。

| 位置 | 先看什么 |
| --- | --- |
| `Santty/Sources/Workspace/WorkspaceViewController.swift` | `newBrowserPane`、`splitFocusedPane`、`makeAgentsPaneController`、`closeHandle(for:)`、`savedWorkspaceTabs`、`restoreTabs` |
| `Santty/Sources/Workspace/Panes/` | `PaneControlling`、`AgentsPaneController` 的宿主和聚焦、`BrowserPaneController` 的 WebKit 生命周期 |
| `Santty/Sources/Herdr/HerdrCoreClient.swift` | `HerdrRemote.id`、`HerdrMachine`、`configuredMachines()` 和连接状态 |
| `Santty/Sources/NativeAgents/NativeAgentRuntimeBridge.swift` | `SanttyAgentServiceRegistry.sshTarget(for:machines:)` 按永久核心 ID 解析 SSH 目标 |
| `Packages/SanttyAgentRuntime/Sources/SanttyAgentRuntime/Daemon/SanttyDaemonClient+LocalTransports.swift` | SSH 的参数和进程管理惯例。桌面走独立二进制通道 |
| `~/t3os/stick/root/usr/local/bin/t3os-space` | `main()` 的列表输出、`display`、`port`、创建、保留与销毁 |
| `~/t3os/stick/root/usr/local/lib/t3os/desktop_mcp.py` | `screen_info`、`open_url`、会话与屏幕的关联 |
| `~/t3os/stick/root/etc/systemd/user/t3os-display.service`、`~/t3os/docs/daily-use.md` | 主屏、认证、人工观看与接管 |

实现前先看 `git status --short`，保留已有改动。全程遵循 Swift 6 严格并发、AppKit 主线程约束、工作区写锁和关闭事务。以当前仓库实现为准，不依赖尚未完成的 daemon 迁移计划。

## 2. 第一版的职责边界

- 入口放在已有 **Remote Herdr Workspace** 的主区域，先支持平铺分屏。可与 Terminal、Agent Chat、Browser 并排。首版不加侧栏入口、全局快捷键、iOS、移动 Relay、机器人代输或剪贴板同步。
- 直接使用用户已配置的 SSH 机器。Herdr 提供机器目录，`santtyd` 继续托管 Agent，t3os 负责虚拟桌面，Santty 负责观看和本地用户输入。不改 `hc connect`、OSC 7501、`santtyd` RPC、远端服务或防火墙。
- 仅列出已存在的桌面。无需为每个 Agent 预分配显示器。Playwright 的无头测试不会产生可见窗口；需要观看时，让 Agent 调用 `screen_info`，再调用 `open_url` 或 `launch`。不要在 Santty 本机打开相同网址来模拟远端画面。
- 首版由用户手选屏幕。Agent Chat 的 `threadID`、Herdr 终端地址、OSC 记录 ID、t3os 会话键之间没有已验证的一一映射。**绝不通过标签、目录名、PID、屏幕序号或最近创建时间自动绑定会话。**
- 「接管」只表示允许本地向当前画面发送键鼠。Xvnc 支持多个观看者，Agent 仍能操作。登录前提示用户先让 Agent 暂停，完成后再让它继续。共享 Linux 账号意味着不同屏幕不构成安全隔离。

## 3. 用户交互

1. 用户在远程工作区选中主区域 Pane，执行 **Pane → New Remote Desktop Pane**，命令面板提供同名入口。沿用自动分屏方向。首屏只显示机器名、刷新按钮和屏幕选择器，不自动发起认证。
2. 列表顶部为 **Main screen**，下方按序号列出当前 Agent 屏幕，例如 `#2 · Codex · frontend · :102`。标签仅作辅助。空列表显示「暂无 Agent 屏幕，请让 Agent 调用 screen_info」，仍可选择主屏。区分空列表、服务不可用、机器离线和 SSH 失败。
3. 选择屏幕后再检查机器与屏幕，连接成功显示画面。顶部原生工具栏始终可见，显示机器、屏幕号、只读或控制状态、切换屏幕、刷新和断开。连接失败在 Pane 内提供原因与重试。断开只回到选择器。
4. 首次显示只读。点击画面只聚焦 Pane。点击工具栏 **Take Control** 后才允许输入；始终显示醒目的 **Return to View Only**。工具栏不能由远程像素覆盖。切换 Pane、Tab、工作区、应用失焦或弹出遮挡界面时自动交回。
5. 关闭 Pane 只分离观看者。重开工作区恢复相同位置和用户命名，显示选择器。不得自动连接上次端口、恢复控制状态或重放任何输入。

建议初始布局：

```text
Remote Herdr Workspace · zpc
┌──────────────────────────┬──────────────────────────────────────────┐
│ Agent Chat / Terminal    │ zpc  [#2 · :102 ▾]  View only  [Control] │
│                          ├──────────────────────────────────────────┤
│ Agent 在远端操作 Chrome  │                                          │
│                          │       等比缩放的远端桌面画面             │
│                          │                                          │
└──────────────────────────┴──────────────────────────────────────────┘
```

## 4. 发现与连接契约

### 4.1 目标选择和身份确认

从具体工作区捕获 `workspaceID + tabID + paneID + remote.id`。每次刷新或连接重新按 `remote.id` 解析机器，调用现有 `sshTarget(for:machines:)`，不把显示名当作目标。仅处理已连接的普通 SSH 档案。对于 `via`、未知目标、需登录或更新的档案，给出对应操作提示，不回退到本机或其他同名机器。

首版明确支持普通 SSH alias、主机名、`user@host`。对包含端口的 Herdr 目标、IPv6、复杂跳转，优先复用仓库已有的安全解析；缺少支持时提示改用 `~/.ssh/config` 的别名。不要自行按冒号切割。拒绝前导 `-`、空白、控制字符和不支持的格式。

用 `/usr/bin/ssh` 和独立参数数组，禁用 TTY、密码交互与 Agent 转发，遵守用户 SSH 配置和主机密钥校验。以下是手工探针，`zpc` 只用于演示。产品代码不可拼接 shell 字符串或信任列表中的命令。

```bash
hc machine ls --json
ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes -- zpc 'hc server status --json'
ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes -- zpc '/usr/local/bin/t3os-space list'
```

验证远端 `.core.id == remote.id`，不匹配、命令失败、非默认 core 无法确认时停止，不读取或发送 VNC 凭据。主机别名可改名，永久 ID 不得替换。异步结果回主线程时再次核对所属容器、controller 实例、目标和连接代次。SSH 目标或机器身份变化立即失效。

### 4.2 解析屏幕列表

`t3os-space list` 返回按 Tab 分隔的行，不提供稳定的会话 ID。以下为测试夹具，`\t` 表示实际 Tab。

```text
1\t:101\t5911\tClaude · demo
2\t:102\t5912\tCodex · demo
```

| 类别 | DISPLAY | VNC 端口 | 发现方式 |
| --- | --- | --- | --- |
| 主屏 | `:99` | 5999 | 固定条目，不在列表中 |
| 私有屏幕 N | `:(100 + N)` | `5910 + N` | 仅限当前列表里的 N，当前版本 1…40 |

- 按前三个 Tab 切分，保留空标签，首三列必须严格匹配数值和映射。拒绝重复序号、越界、坏编码和不完整行，异常时禁止沿用旧选择。建议限制输出 64 KiB，标签清除控制字符并限制显示长度，作为纯文本渲染。
- 端口由通过校验的 N 算出，不能让输出指定任意转发目的地。列表首次打开、手动刷新、连接前获取；无需全局轮询。主屏能否使用独立判断，缺少 `t3os-space` 时不要把任意 SSH 主机当作 t3os。
- t3os 当前在会话断开后通常保留屏幕 30 分钟，最多保留 3 个等待恢复的屏幕，服务重启或回收可提前结束。列表可能含保留中的屏幕。编号和端口都可复用，重读列表也无法完全排除复用竞态。断线即清空画面并返回只读选择器；用户必须先看到当前画面才能接管。

### 4.3 RFB 传输

每个正在观看的 Pane 单独持有一个 SSH 子进程。用 OpenSSH 的 `-W` 把 stdin/stdout 直接连到远端回环地址，不监听本机 TCP 端口，不使用远端 shell、不需要 websockify、Tailscale 专用 SDK 或新服务。

```bash
# 示例只展示参数。实际由 Swift Process 读写二进制管道，不把画面打印到终端。
/usr/bin/ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes \
  -o ForwardAgent=no -o ClearAllForwardings=yes -o ConnectTimeout=10 \
  -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
  -W 127.0.0.1:5999 -- zpc
```

此通道是双向二进制 RFB。禁止用按行读取的 `StdioLineTransport`，禁止混入 stderr。后台并发排空 stderr，仅保留有上限的脱敏错误分类。区分主机密钥变化、权限不足、禁止 TCP 转发、端口拒绝、认证失败和连接中断。禁止自动修改 SSH 配置、改走裸 VNC 或关闭安全检查。

## 5. 内嵌查看器与输入

### 5.1 先做一个能被证伪的原型

建议使用独立 `WKWebView` 加随 App 打包的 [noVNC v1.7.0](https://github.com/novnc/noVNC/releases/tag/v1.7.0)，由其实现 RFB、VncAuth、解码与画布。不要自己实现密码算法或 RFB 解码器。第一步单独验证 macOS 14 上的加载、认证、画面与输入，再接入工作区。

```text
AppKit 工具栏 + WKWebView（本地、无持久化）
       ↕ noVNC RFB / JS 字节通道
Swift 二进制管道 ⇄ /usr/bin/ssh -W ⇄ zpc 回环地址上的 Xvnc
```

- [RFB API](https://github.com/novnc/noVNC/blob/v1.7.0/docs/API.md) 支持传入 WebSocket 或 RTCDataChannel。拟利用 [Websock.attach](https://github.com/novnc/noVNC/blob/v1.7.0/core/websock.js) 的通道形状接 Swift 管道。**自定义通道属于依赖版本实现细节**。原型必须覆盖属性检查、连接事件时序、分片、发送、关闭和认证；锁定版本并加兼容测试。不能假定 WKWebView 可直接打开 `vnc://` 或让 WebSocket 直连裸 RFB。
- JS 对象显式提供 `send`、`close`、`binaryType`、`protocol`、`readyState` 和 `onopen/onmessage/onerror/onclose`。等待监听器就绪再交付首包。接收端交付 ArrayBuffer；发送端立即复制有效字节范围，避免底层缓冲复用。
- Swift → JS 可先用 `callAsyncJavaScript` 的结构化参数传有界 Base64 分块，JS → Swift 用专属脚本消息通道。按方向串行，检查来源、代次、类型、长度和顺序。先用 64 KiB 分块、单向 1 MiB 排队上限实测；高水位暂停读，消费后恢复，超时或无法限流就断开。不得丢弃 RFB 字节或按图片帧节流。测量滚动、连续输入和后台 CPU，瓶颈定位后再决定是否更换传输实现。
- 只打包所需上游资源，固定版本和校验值，记录更新方式、许可证、第三方声明和对应源码位置。检查 `Project.swift` 的资源复制和 Release 包内目录结构；运行时不得访问 CDN。可将 ES 模块预打包为离线资源，实测 WebKit 的安全上下文、Web Crypto、CSP 与模块加载。若不兼容，先提交原型结果和替代方案，不放宽全局 WebKit 安全策略。
- 使用隔离的非持久化 WebView，禁用外部导航、弹窗、下载、外部请求和剪贴板同步。只允许受信的本地顶层文档调用桥；不得复用普通 Browser 的导航或脚本环境。桥只面向当前连接，不能指定主机、端口、文件或执行命令。销毁时移除 handler 和所有回调。

原型接线顺序为创建本代的本地文档与通道 → 注册 noVNC 事件 → 交付 SSH 首包 → 按需请求凭据 → RFB 连接成功 → 确认首个有效画面。区分协议连接成功和实际出图；用固定测试图案验证可见区域，避免把空白 canvas 当成完成。上游 API 未直接提供的事件不应假设存在。

### 5.2 认证与观看

t3os 使用 VncAuth。同一台机器上的屏幕共用密码。Mac 上安装器保存的是 `~/.config/t3os/vnc-password`，远端 `~/.config/t3os/vncpasswd` 是服务器使用的文件。首版用原生安全输入框，也可让用户显式选择 Mac 上的密码文件。不要把来自某台安装机的密码自动发给所有 Herdr 主机。

- 仅在已验证的目标、有效连接代次和 noVNC 的 `credentialsrequired` 事件同时满足时，经受限桥调用 `sendCredentials`。只支持所需的密码类型。拒绝匿名认证与非预期认证方式；在原型阶段核实库的协商行为，认证策略无法确认时不要开放控制。
- 首版不持久化密码，断开后清理引用并销毁会话页面。认证失败只允许手动重试，防止 Xvnc 锁定。密码、原始流、截图、键盘输入、页面标题和完整 SSH 参数不得写入日志、诊断、URL、命令行、工作区或 CLI 输出。
- 使用共享连接选项 `shared: true`、`viewOnly = true`、`scaleViewport = true`、`resizeSession = false`。t3os 当前默认画面 1440×900，以实际协商尺寸为准。等比缩放、留边，禁止更改远端分辨率。优先让 noVNC 自己处理画布坐标，避免 Retina 下二次换算。

### 5.3 输入与生命周期

| 状态 | 允许的操作 | 离开条件 |
| --- | --- | --- |
| 选屏／发现中 | 刷新、选择、关闭 | 已校验的目标进入连接 |
| 连接中／等待认证 | 取消、提交本次凭据 | 收到首帧后进入只读，失败则回到可重试状态 |
| 只读 | 观看、切换、断开、显式接管 | 仅用户在前台操作工具栏才进入控制 |
| 控制中 | 键鼠、滚轮、交回 | 失焦、换屏、隐藏、断线、关闭时立即撤销 |
| 断开／失败 | 展示脱敏原因、重新发现 | 从新连接开始，旧数据全部作废 |
| 关闭中 | 无 | 本地资源全部释放后由关闭事务提交布局 |

- 双重门控。原生层在只读时拦截内容区输入，JS 层保持 `viewOnly`。只读时仍需发送 RFB 握手和刷新请求，不能简单阻断全部出站流量。只有当前窗口为 key、Pane 真实聚焦且已接管时才传递用户输入。保留 macOS 及 Santty 的退出、切换、关闭快捷键；中文输入、修饰键、滚轮及拖动要单独实测。
- 交回时先停止接纳新事件，在仍有效的旧连接上释放按下的键与鼠标按钮，再切回只读并归还 responder。连接已断时清空本地状态，绝不在新连接补发。不要靠 JS `blur` 的隐含行为保证释放。
- 每次换屏、断开、重新连接分配新代次。丢弃迟到的进程退出、读写完成、密码回调、视图事件。后台标记不可见时交回控制，首版允许断开以避免隐藏画布持续解码；重新可见时回到选择器。普通布局调整或短暂 reparent 不应触发永久关闭。
- 管道 I/O、等待子进程退出在主线程外完成。断开时撤销输入、取消发现任务、关闭桥和管道、有限时等待并回收自己创建的 SSH 子进程。清理必须幂等，分离本地查看器即可，禁止发送远程 kill、清理浏览器 Profile、取消 VNC 共享或重启任何 daemon。

## 6. Santty 集成清单

| 模块 | 实现点与验收约束 |
| --- | --- |
| `Santty/Sources/Workspace/Panes/RemoteDesktopPaneController.swift`（新增） | 遵循 `@MainActor PaneControlling`。复用宿主布局、焦点、命名、标题和外观回调。工具栏与连接状态属于 controller。不要创建 Terminal 会话或向远端发送本机控制 socket。 |
| `Santty/Sources/RemoteDesktop/`（建议新增） | 拆出可独测的屏幕列表解析、SSH 子进程与 WebView 桥。用可替换的字节流测试，不建立全局远程桌面单例。 |
| `WorkspaceViewController.swift` | 仿照 `newBrowserPane` 调用自动分屏与工厂；统一菜单校验、命令面板和操作入口。检查焦点导航、切换工作区、图标、标题、缩放、替换、浮动和 detached 路径。禁用首版未支持的操作。 |
| `App/AppMenu.swift`、`Settings/KeybindingAction.swift` | 增加命令 `pane.remoteDesktop.new`，无默认键。仅主区、可分屏且有远程工作区时可用。侧栏、Local、本地 Herdr 不得借用后台远端。 |
| `Terminal/PaneCloseTransaction.swift` 和工作区关闭路径 | 将 controller 的 `PaneCloseHandle` 纳入 `closeHandle(for:)`，使用 `.awaitedOwner`，两种意图均归一到 `.detach`。资源包括连接中的任务和子进程。遵守 validate → begin → finish → 容器与实例复核 → 同步提交。取消或失败保留布局，不能靠 deinit 等待进程。 |
| `Workspace/Model/SavedWorkspace.swift`、`WorkspaceStore.swift` | 按下节保存和校验。覆盖当前和后台 workspace 的还原，不能触发 `savedWorkspaceTabs` 最后的未知类型断言。 |
| `Santty/Shared/CLIPaneCommand.swift`、CLI 路由及列表 | `list` 明确返回 `remoteDesktop`，修正末尾默认归为 browser 的路径。首版不扩充 CLI 创建、URL、读屏或输入能力。普通聚焦、重命名和关闭走原有授权和事务。 |
| `Project.swift`、资源和文档 | 仅 Mac target 打包查看器资源，核实归档产物。更新 [Herdr](../herdr.md)、[工作区](../workspaces.md)、[CLI](../cli.md) 的入口、边界和故障提示。 |

### v10 保存与兼容方案

现有 `SavedWorkspace.Pane.Kind` 是封闭的 Codable 枚举。直接在同一 v10 文件中写陌生枚举值会让旧版解码失败，可能触发备份恢复。根目录约定只读写 v10。建议采用以下**仅限磁盘编码**的降级方案，先用旧版解码器做夹具测试。

1. 在 `SavedWorkspace.Pane` 增加可选 `remoteDesktop: Bool?` 标记。桌面写成 `kind = .browser`、`remoteDesktop = true`、`browserURL = nil`。其他类型省略标记。旧版展示空 Browser，重新保存会丢失标记，需明确记录该降级行为。禁止用伪造 URL、名称前缀或终端绑定编码。
2. 新版按标记在普通 Browser 分支之前恢复独立 controller。真实远端仅取自该 Tab 所属工作区的 `herdrRemote`，不重复保存连接地址。允许 Pane UUID、分屏布局、用户名称和通用标题。屏幕号、标签、地址、密码、截图、接管状态均不保存。
3. 在 `validateKind` 中拒绝标记与本地、侧栏、非 Browser、非空 URL、Agent 元数据、终端绑定或不支持的布局组合。检查模板中的 `cwd`、缩放和其他可选字段，禁止将远端元数据带入本地路径处理。保留现有文件大小、原子写入、读写权限、备份和 writer lock 行为。
4. 运行时依据 controller 类型判定行为，不让桌面获得 Browser 的地址栏、打开链接、换页或 CLI 能力。若产品要求旧版重新保存仍可无损回读，先另行设计明确的版本迁移，不能静默写入不兼容 v10。

## 7. 实施顺序与完成条件

### 阶段 A　独立原型

- [ ] 从 `hc` 档案选择测试主机，SSH 核心 ID 核验、列表解析和主屏 RFB 握手可重复执行。单测用固定数据，默认不访问真实机器。
- [ ] 独立 WebView 显示首帧，完成 VncAuth、缩放、只读与显式接管。实测主屏与私有屏幕各一次。拒绝意外认证成功、无密码连接和页面越权。记录 macOS 版本、依赖版本、首次出图时间、滚动时 CPU 和峰值内存。
- [ ] 离线打包可复现，断开后无 SSH 子进程泄漏。若字节通道、认证或 WebKit 隔离无法满足要求，在该阶段解决，先不修改工作区格式。

### 阶段 B　接入工作区

- [ ] 完成新建入口、选择器、错误重试、焦点和键鼠交回。新 Pane 不改变现有 Browser 的行为。
- [ ] 接入关闭事务、v10 持久化、后台工作区恢复和 CLI 正确分类。选屏后断网、换机器、睡眠唤醒和 WebContent 崩溃均安全回到只读选择器。
- [ ] 确认同一主机两个 Agent 可独立显示，不抢焦点或串输入。关闭任一 Pane 不影响另一个，也不影响 Agent。

### 阶段 C　自动化回归

| 测试落点 | 最少覆盖 |
| --- | --- |
| 新增 `RemoteDesktopDiscoveryTests` | 空输出、中文及重复标签、Tab、截断、越界、重复 ID、异常端口、命令注入字符、别名改名、同名换 core、`via`、密钥变化 |
| 新增 `RemoteDesktopTransportTests` | 模拟通道分片与合包、零字节、超时、认证失败、背压、stderr 洪泛、进程提前退出、旧代次回调、重复关闭和资源回收 |
| 新增 `RemoteDesktopPaneTests` | 首帧前不能接管、只读无键鼠、焦点切换交回、按键和鼠标释放、Retina 坐标、切换屏幕后不重放、拒绝外部导航和伪造桥消息 |
| `AppMenuTests`、`WorkspaceViewControllerTests`、`CLIPaneTests` | 菜单和命令面板一致，侧栏禁用、分屏位置正确、CLI 类型正确、禁止读取或注入、普通 Browser 和 Agent Pane 不回归 |
| `WorkspacePersistenceTests`、`WorkspaceCloseLifecycleTests`、`PaneCloseTransactionTests` | 新旧 v10 夹具、非法组合、无敏感字段、后台恢复、连接中关闭、混合 Pane 批量关闭、失败保留布局、取消后重试、窗口退出 |

在仓库根目录按项目约定执行，保持开发者已有的 FlowDeck 目标设置：

```bash
rtk flowdeck config get --json
# 新增资源或变更 manifest 时先重新生成工程
rtk mise run tuist:generate
rtk flowdeck build
rtk flowdeck test -s Santty --test-targets SanttyTests,SanttyTerminalTests --json
```

### 阶段 D　真机验收

1. 在已授权的测试主机上确认 `hc machine ls --json` 与远端核心 ID 匹配。无活动 Agent 时选主桌面，应能看到底部 t3os 面板。无私有桌面属于正常状态。
2. 在独立终端前台执行 `ssh -t zpc /usr/local/bin/t3os-space hold`，保留该终端。刷新后应看到 `manual test`，选中并验证只读。关闭 Santty 查看器后，测试桌面仍存在。回到原终端按 Enter 结束自己创建的测试屏幕。不能借用或销毁用户现有会话。
3. 在远端已有 desktop MCP 的 Codex 或 Claude Code 会话中发送下面的指令。若 Agent Chat 的具体 provider 未暴露该 MCP，使用远端 CLI 完成验收，并单独记录 provider 差异。

   > 调用 screen_info 获取你的桌面，告诉我屏幕编号。用 open_url 在该屏幕的 Chrome 打开 <https://example.com>，保持窗口打开，暂停操作等我确认。

4. 在 Santty 里选择对应屏幕，确认标题、首帧和缩放。只读时点击不能导航。接管后在地址栏输入无敏感内容，按住修饰键切到别的 Pane，确认已交回且按键未卡住。让 Agent 继续操作，验证可实时观察。
5. 断开自己创建的测试连接，重试后仍需选屏。用模拟列表复用同一 N 验证旧输入永不重放。退出再打开 Santty，布局应保留，未自动连接。检查本地无残留转发进程、意外监听端口或密码日志。

**本次写文档已验证**　开发 Mac 上的 `hc` 机器 ID 与测试机 `zpc` 返回的核心 ID 相同；列表命令正常返回空列表；通过 `ssh -W 127.0.0.1:5999` 收到 `RFB 003.008`。只读了协议头，没有认证、读取画面或接管。内嵌渲染、输入、持久化和真机闭环均需在实现阶段验证。

## 8. 后续会话启动指令

> 请阅读仓库根目录 AGENTS.md 和 docs/plans/remote-desktop-pane.md，在 Santty macOS 端实现 t3os Remote Desktop Pane。先核对当前分支与文档基线，完成阶段 A 的真实 RFB 首帧和只读安全验证，再按阶段 B、C、D 接入与测试。保留现有用户改动，复用 Herdr 的机器身份和现有关闭事务。不要把测试机名硬编码进产品，不修改远端 daemon 或安全设置。交付时列出通过的测试、真机证据和未验证项目。
