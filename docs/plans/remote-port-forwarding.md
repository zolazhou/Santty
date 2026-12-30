# Remote Workspace 端口转发

目标是在 Mac 上打开 ZPC 的 Vite 网址，保留 HTTP、WebSocket HMR、TLS 和原始路径。ZPC 只需主动连接 Relay。浏览器访问本机回环地址，远端服务无需对公网监听。

## 第一阶段 · 可独立验证的 Relay 通道

已实现 [CLI 转发和设备授权](../cli.md#forward-a-development-server-through-relay)。本机隔离环境已验证真实 Chrome、Vite 和 Relay 全链路，跨机器验证待完成。

- 复用现有 CLI 的已配对 Relay target 和主机公钥校验。以 `santty --target zpc forward 5173 3000` 启动前台转发，单独运行时无需启动 Mac GUI 或安装 SSH。支持显式 `本地:远端`，省略本地端口时优先同号，冲突改用系统分配的端口。只监听 127.0.0.1。
- 在目标机器通过本地管理接口按设备明确授权端口，默认空集。只能拨号 127.0.0.1 和 ::1，禁止网关自身端口。撤销、权限收窄或连接丢失时释放相关 TCP 连接。配对本身仍具备现有移动端 API 权限。
- 每次 forward 为同一主机创建独立的加密会话。认证时请求端口集合并要求显式确认，旧主机不支持时关闭。会话内复用 TunnelFrame 编解码，每个浏览器连接分配独立 ID，使用有界队列和写入后返还的额度，支持 EOF 半关闭。仅在专用会话内使用二进制帧，普通会话继续由 Herdr 处理。Relay 不解析端口或业务数据。
- 保持本地监听地址，隧道中断后重新认证。断线期间拒绝新请求，丢弃旧连接，不重放。明确撤权或认证失败时退出。
- 验收使用临时 HOME、真实 relay、daemon 和 CLI。覆盖默认拒绝、冲突、并发、长连接、大于窗口的数据、断线、撤权及原有控制链路。发布前在 Linux ZPC 和 Mac 浏览器验证 Vite 热更新及延迟。

### 协议与回归测试

- 本地 Unix socket 的 `mobile.ports` 方法按 `deviceID` 管理端口。省略 `ports` 查询，传数组替换，空数组撤销。网关持久化时省略空权限，旧设备默认拒绝。
- Relay 内层认证请求携带 `forwardPorts` 数组。双方必须确认同一列表，后续只处理加密的 appBinary。每个消息封装一条 v1 TunnelFrame，Open 使用递增非零 ID 和两字节小端端口。Data 最多 32 KiB，空 Data 表示单向 EOF，Close 中止双向连接。每个方向初始 8 帧，写完一帧返回 1 个 Credit。ID 0 用于 Ping/Pong。
- 运行 `cargo build --workspace --locked` 后执行 `python3 -B SanttyCLI/tests/remote.py`。运行 `cargo test --workspace --locked` 验证协议样本及服务端回归。

## 第二阶段 · macOS 工作区

- 用已配对公钥和远端 herdr.status 返回的永久 coreID 校验关联，不能靠机器别名选中另一台主机。单独接入无 SSH 的 Workspace 终端及 Agent 路由，保留现有 hc machine 配置和 v10 布局语义。
- 按主机共享转发会话，以主机和远端端口去重，记录 Workspace 引用。切换标签不停止，最后一个引用关闭时释放，停止转发不结束远端服务。
- Ports 面板支持手动添加、复制、打开、停止和连接状态。终端及 Agent 的显式 ⌘ 点击只处理 loopback HTTP(S)，保留路径、查询及 fragment。失败时显式报错，禁止静默打开本地同名服务。
- 直连 WebSocket 可复用同一转发协议。SSH stdio 当前只支持文本，需独立二进制通路或 SSH 本地转发适配器。路由变更必须重新校验主机身份。

## 后续

在远端按需发现属于工作区的服务，发现不自动授权。Browser Pane 的独立 loopback 代理另行验证，尤其是跨端口 API、IPv6、来源隔离和隧道不可用时的行为。共享主机上还需评估本机监听的同用户访问限制。
