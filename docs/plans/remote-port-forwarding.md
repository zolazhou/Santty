# Remote Workspace 端口转发

目标是在 Mac 上打开 ZPC 的 Vite 网址，保留 HTTP、WebSocket HMR、TLS 和原始路径。ZPC 只需主动连接 Relay。浏览器访问本机回环地址，远端服务无需对公网监听。

## 第一阶段 · 可独立验证的 Relay 通道

已实现 [CLI 转发和设备授权](../cli.md#forward-a-development-server-through-relay)。已在 Mac Chrome 和 Linux ZPC 之间通过 Relay 验证 Vite 页面、WebSocket 热更新、端口冲突和设备授权。

- 复用现有 CLI 的已配对 Relay target 和主机公钥校验。以 `santty --target zpc forward 5173 3000` 启动前台转发，单独运行时无需启动 Mac GUI 或安装 SSH。支持显式 `本地:远端`，省略本地端口时优先同号，冲突改用系统分配的端口。只监听 127.0.0.1。
- 在目标机器通过本地管理接口按设备明确授权端口，默认空集。只能拨号 127.0.0.1 和 ::1，禁止网关自身端口。撤销、权限收窄或连接丢失时释放相关 TCP 连接。配对本身仍具备现有移动端 API 权限。
- 每次 forward 为同一主机创建独立的加密会话。认证时请求端口集合并要求显式确认，旧主机不支持时关闭。会话内复用 TunnelFrame 编解码，每个浏览器连接分配独立 ID，使用有界队列和写入后返还的额度，支持 EOF 半关闭。仅在专用会话内使用二进制帧，普通会话继续由 Herdr 处理。Relay 不解析端口或业务数据。
- 保持本地监听地址，隧道中断后重新认证。断线期间拒绝新请求，丢弃旧连接，不重放。明确撤权或认证失败时退出。
- 验收使用临时 HOME、真实 relay、daemon 和 CLI。覆盖默认拒绝、冲突、并发、长连接、大于窗口的数据、断线、撤权及原有控制链路。发布前在 Linux ZPC 和 Mac 浏览器验证 Vite 热更新及延迟。

### 协议与回归测试

- 本地 Unix socket 的 `mobile.ports` 方法按 `deviceID` 管理端口。省略 `ports` 查询，传数组替换，空数组撤销。网关持久化时省略空权限，旧设备默认拒绝。
- Relay 内层认证请求携带 `forwardPorts` 数组。双方必须确认同一列表，后续只处理加密的 appBinary。每个消息封装一条 v1 TunnelFrame，Open 使用递增非零 ID 和两字节小端端口。Data 最多 32 KiB，空 Data 表示单向 EOF，Close 中止双向连接。每个方向初始 8 帧，写完一帧返回 1 个 Credit。ID 0 用于 Ping/Pong。
- 运行 `cargo build --workspace --locked` 后执行 `python3 -B SanttyCLI/tests/remote.py`。运行 `cargo test --workspace --locked` 验证协议样本及服务端回归。

## 第二阶段 · macOS 工作区入口

- 已接入远端 Workspace 工具栏的 Ports 面板。输入远端端口即可尝试转发，连接后可复制地址、打开、停止，也可查看重连状态和重试失败的连接。默认尝试机器同名 target，设置中可选其他名称，校验成功才按 coreID 记住名称。
- 缺少配对时，通过 Pair This Mac 明确确认配对。复用工作区的 `machine.exec`，按永久 coreID 调用远端管理命令。配对数据经管道交给 Mac 内置 CLI，设备令牌只由 CLI 持有。配对会授予常规移动端 API 权限并替换未使用的配对码。
- 已配对的 Machine 使用首个 Relay。自 1.5.21 起，主机可通过本地命令 `santty server mobile ports <device-id> --self-service on` 委托单台设备自行追加端口，默认关闭。点击 Allow 后，CLI 核对主机、coreID 和设备，再在加密认证中一次性发送 `allowDevice`。主机仅向当前认证设备原子追加单个非网关端口，最多 64 个。断线不重放授权。改用 `--self-service off` 可保留现有端口并关闭委托，替换或清空列表也会关闭委托。
- 旧工作区缺少端口授权时，内置 CLI 从已认证的 Relay 会话获取设备 ID，并核对永久 coreID。用户点击 Allow 后，核对远端公钥、读取设备已有端口、复查列表后追加所选端口并验证返回值。成功后重试原链接。当前主机接口按列表整体写入，仍需避免同时从其他客户端修改同一设备的授权。
- 同一窗口按 coreID 和远端端口去重并记录 Workspace 引用。端口集合在认证时固定，因此不同端口各用一个 CLI 进程和 Relay 会话，增加或停止端口不会打断其他端口的 HMR。切换工作区取消待打开的链接，保留转发。最后一个引用关闭或 App 退出会释放本地监听，远端服务继续运行。
- 终端及 Agent 的 ⌘ 点击仅转发 HTTP(S) 开发地址，保留路径、查询及 fragment。失败时显示错误，禁止静默打开本地同名服务。

## 后续

现有 Workspace 仍通过 hc machine 连接终端和 Agent。后续单独接入纯 Relay 工作区路由，保留 v10 布局语义。评估同主机动态增减端口时共享会话。直连 WebSocket 可复用同一转发协议。SSH stdio 当前只支持文本，需独立二进制通路或 SSH 本地转发适配器。路由变更必须重新校验主机身份。

在远端按需发现属于工作区的服务，发现不自动授权。Browser Pane 的独立 loopback 代理另行验证，尤其是跨端口 API、IPv6、来源隔离和隧道不可用时的行为。共享主机上还需评估本机监听的同用户访问限制。
