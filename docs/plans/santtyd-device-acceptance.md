# 给下一位 Agent 的 Santty 实机验收任务

请继续 Phase 3 跨主机验收。先读 `AGENTS.md`、`docs/plans/santtyd-rust-roadmap.md` 和 `docs/plans/santtyd-macos-milestone-2.md`。检查工作区，保留用户改动，安全同步 `origin/main` 并核对最新 Santty daemon contracts。Linux 的单地址 Bonjour 修复起于 `5d7ca5e`。上一轮临时实例、名称和配对身份均不可复用。不要进入 Phase 6。

## 准备

1. 先确认用户能操作已安装 Santty 的真实 iPhone，具备同一受信 Wi-Fi、相机、本地网络权限和蜂窝数据。取得已授权的公网 WSS Relay 基础地址。如需令牌，从用户指定的私有测试文件取值，不在聊天、命令行参数、进程列表或日志中传递令牌。不查找或复用生产配置。
2. 运行 `cargo build --locked -p santtyd -p santty-relay`。在仓库外建立权限 0700 的短路径临时目录。从空环境启动，每项显式设置独立路径，包括 HOME、SANTTY_HOME、HC_SOCKET、XDG_RUNTIME_DIR、XDG_CONFIG_HOME、XDG_STATE_HOME、XDG_CACHE_HOME 和 TMPDIR。使用可控 PATH，只引入必需的工具。给 HOSTNAME 指定唯一的 Santty 测试别名。不要继承宿主机的 socket、data-dir、凭据或父终端环境。
3. 从临时工作目录用绝对路径启动 `santtyd --socket <独立路径> --data-dir <独立目录> run`，记录子进程 PID。所有管理操作仅连接该 UDS，先比对 `daemon.hello` 的 PID、协议 2 和版本 1.5.5。在同一隔离环境启动 `hc server start`，核对其 PID、socket、空终端列表和 `herdr.status` 对应的 core ID。
4. 使用 UDS 的 `mobile.configure`，设置 `enabled=true`、`bindHost` 为物理 Wi-Fi 网卡的私有 IPv4、`port=0`，按授权传入 `relayEnabled`、`relayURL` 和可选的 `relayHostToken`、`relayClientToken`。只读取所需的状态字段。确认监听端口、仅一个 LAN 直连地址、Relay 状态 connected 和初始设备数 0。完整状态和配对载荷可能包含令牌。不要直接打印或保存。
5. 创建仅本次使用的 `route-check` 终端。在专用进程中按行读入固定标记，按接收顺序返回 ACK、标记名、该标记次数和总序号。每次输入都计数，不能在服务端去重。通过 `herdr.terminal.list` 核对唯一终端，记录 core ID 和地址的内部对照值。持续订阅 `herdr.events.subscribe`，仅记录事件种类、顺序和必要的脱敏标记。

## 实机步骤和证据

| 步骤 | 需要取得的实际证据 |
| --- | --- |
| 自动发现 | iPhone 在 Hosts → Add Host → On Your Network 自动出现正确别名。手动输入 IP、仅看到 Linux 本机组播均不算通过。 |
| 扫码 | 用户就绪后在受信本地屏幕临时显示本次二维码。iPhone 用 Scan QR Code 配对，核对 hostID、公钥与 Relay 主机身份、设备数 0 → 1。只记录匹配结果。 |
| 局域网 | 选 Auto (LAN First)，Active Route 显示 LAN。在专用终端启用交互，输入一次 LAN1，手机与主机均见 ACK LAN1 n=1 seq=1。 |
| 蜂窝切流 | 用户在系统设置中关闭 Wi-Fi，排除 VPN 和 Tailscale。不要手动切路由或重新配对。核对 Active Route 自动变为 Relay，主机端对应时段 activeStreams 增加。仅主机 WSS connected 不足以证明蜂窝切流。 |
| 连续性 | 核对同一设备、主机、公钥、core、原终端和计数进程。输入一次 CELL2，确认 ACK CELL2 n=1 seq=2。对照两端事件和重连快照，检查遗漏、重复输入和重复事件。可恢复 Wi-Fi 再用 BACK3 验证。 |
| 撤销 | 先在测试主机通过 `mobile.device.revoke` 撤销本次设备，确认设备数归零、旧流断开。服务仍在线时用该 iPhone 原身份尝试重连，确认认证被拒。区分认证失败、网络不可达和手动断开。 |

缺少条件可先执行可用步骤。逐项记录用户观察与主机侧事实，明确通过、失败、阻塞或未执行。禁止用本机探测、CI、模拟器或本地 Relay 顶替实机结果。

## 收尾

只停止已核对归属的测试终端，撤销本次设备、禁用测试 Mobile 和 Relay、排空测试 daemon、停止隔离 hc。确认进程、监听端口、socket 和临时目录已清理。请用户移除手机上的测试主机并恢复网络设置。不要清理生产主机或共享终端。

遇到兼容问题直接修复并补回归。复跑无豁免协议扫描、Cargo workspace、三包 Clippy 和 rustfmt、两种 Linux musl 构建。若涉及客户端互操作，在 macOS 用外部 Rust daemon 复跑 Bonjour、Mobile、Relay 和真实隔离 hc 测试，必要时按第二次里程碑清单全量复验。记录实际 SHA 和脱敏证据，更新路线图、提交并 push，核对 CI。保留 CryptoKit 历史签名字节差异、严格验签与原黄金契约，不改生产 target、Swift 服务端、binaryVersion 或发布流程。
