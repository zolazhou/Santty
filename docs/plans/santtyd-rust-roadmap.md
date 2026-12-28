# `santtyd` Rust 迁移与 Linux 一等公民路线图

> 目标：将 `santtyd` 统一迁移到单一 Rust 实现，同时服务 **Linux（静态 musl 单文件，一等公民，且支持直接在 Linux 上完成主开发）** 与 **macOS（`Santty.app/Contents/Helpers/santtyd`）**；在不破坏现有 `Santty`（macOS）、`SanttyiOS`、`santty` CLI、`santty-relay` 与 `hc` 协议和本地数据的前提下，通过**全自动化契约与差分验证体系**保障协议一致、数据兼容，彻底避免人工核对。

---

### Phase 6 切换记录（2026-12-28）

macOS 和 Linux 统一构建 Rust `santtyd` 1.5.6，协议保持 v2。Release 使用 macOS 通用二进制，Linux 发布 x86_64 和 aarch64 静态 musl 文件。构建与签名步骤见[发布文档](../releasing.md)。在隔离目录验证了旧 Swift 1.5.5 空闲排空后，客户端再次连接会启动 Rust 1.5.6。

macOS 和 iOS 共用 `Packages/SanttyAgentClient`。Swift 服务端、旧 target 和 Linux Swift SDK 构建路径已移除。旧实现保留在 Git 提交 `cdbd7f4`。本次按维护者要求提前退役，未经过原计划的 1–2 个稳定版灰度。Developer ID 导出、公证、正式发布和[跨主机实机验收](santtyd-device-acceptance.md)仍需独立验证。

本次在 macOS 上验证了以下项目。

| 检查项 | 结果 |
| --- | --- |
| 协议与版本 | 54 个 RPC、7 个通知及二进制版本一致 |
| Rust workspace | 35 项通过，Clippy 无警告 |
| Swift 客户端 | 38 项通过，包含隔离 hc、Relay 和 Rust 产物回读 |
| macOS App 和终端 | 1134 项通过，1 项因系统未提供窗口圆角 getter 跳过 |
| 打包 | Release 内嵌 helper 通过双架构、签名与版本检查，iOS 模拟器构建通过 |
| Linux 交叉构建 | 两个架构均为静态 ELF，本次未在 Linux 主机执行 |

旧 Swift 适配器的内部测试随实现退役。保留的 UI 测试使用替身，进程级行为由 Rust 转录回放、交互测试和 Swift 客户端黑盒测试覆盖。没有逐项验证所有第三方提供商的真实会话。

### 切换前的历史记录（Phase 1–5）

#### 2026-12-28 Linux 单地址 Bonjour 修复及实机准备

**Phase 3 仍待真机验收。** 本轮未收到同网真实 iPhone 的操作结果，也未取得已授权的公网 WSS Relay 地址及所需测试配置。没有使用用户原有账户或生产配置。以下结果只覆盖主机端，未用自动化或本机组播代替跨主机实测。

- 工作区干净，安全同步到 `25fedf47fb932e23a81161d832941393f0811541`，[基线 CI](https://github.com/zolazhou/Santty/actions/runs/52259789958) 三项通过。测试代码为 [`5d7ca5e956275a25812782a64e534a3f3d980470`](https://github.com/zolazhou/Santty/commit/5d7ca5e956275a25812782a64e534a3f3d980470)。Ubuntu 26.04.1 LTS x86_64，内核 7.3.0-23-generic，Rust 与 Cargo 1.101.0，Python 3.14.4，Git 2.53.0，hc 0.1.23。
- 隔离环境从空环境启动，使用私有 HOME、SANTTY_HOME、HC_SOCKET、XDG runtime/config/state/cache、工作目录、UDS 和数据库。用 `daemon.hello` 比对进程 PID、协议 2 和 binaryVersion 1.5.5，检查数据库和 Mobile 配置权限为 0600。只绑定 Wi-Fi 网卡的私有 IPv4，端口由系统分配，直连候选只有 LAN，未绑定 Tailscale。
- 同一测试身份修复前后均通过 `/health`。修复前明确指定 Wi-Fi 地址时，7 秒内未收到匹配广播。Rust 仅在通配或回环绑定时注册 mDNS，Swift 在 TCP 监听成功后启动 Bonjour。修复后只在指定的活动 LAN 地址注册，保留通配与回环处理。独立 UDP 接收器在同一 Linux 主机的 Wi-Fi 接口观察到 `_santty._tcp.local.`，核对 TXT 的 hid、v=2、端口和 IPv4 均匹配。新增 `discover_bound_lan_only` 回归，覆盖 LAN、Tailscale、隧道、容器和不存在的地址。
- Linux 基线 Cargo 33 项通过。修复后首次复跑沿用前一轮导出目录，两个语料测试因文件已存在而失败。换用全新私有目录后 `cargo test --locked --workspace` 34 通过、0 失败、0 忽略。未覆盖既有导出、修改黄金样本或放宽断言。无豁免路由检查 54/54 RPC、7/7 通知，指定三包 Clippy `-D warnings` 和 rustfmt 通过。x86_64 和 aarch64 musl release 均无 INTERP 或 NEEDED，独立 version、hello、drain 和 socket 清理通过，aarch64 本机使用 QEMU。
- 清理时收到与测试终端匹配的 finished 事件，确认测试设备数为 0、daemon 已排空、两个进程均退出、独立 socket 已移除、监听端口已关闭。已删除临时目录及测试身份。

| 实机检查 | 脱敏证据与状态 |
| --- | --- |
| iPhone 同网 Bonjour 发现 | Linux 组播已观察到，手机端未确认，待验 |
| 公网 WSS 与扫码配对 | 缺授权测试配置，Relay 未启用，未生成配对码，设备数为 0，待验 |
| LAN 直连输入输出 | 独立 hc 初始为空，创建一个专用 PTY，UDS 事件快照的 core 和终端地址一致。没有 iPhone 输入回执，待验 |
| 关闭 Wi-Fi、排除 VPN/Tailscale、蜂窝自动切流 | 缺手机路由和公网活动流证据，待验 |
| 身份与原会话恢复、事件连续性、输入去重 | 没有切换前后对照，待验 |
| 实机撤销与拒绝重连 | 没有已配对的测试设备，未执行，待验 |

后续按[实机验收交接](santtyd-device-acceptance.md)重新创建临时实例，记录用户观察与两端证据。macOS 应复跑指定网卡和回环 Bonjour 发现、Mobile 网关、Relay 以及隔离 hc，核对 Apple 平台的接口选择。第二次 macOS 全量记录对应此前版本。Phase 1 的 CryptoKit 历史签名字节差异继续保留，严格验签、跨语言互验、篡改拒绝和压缩帧对照的要求不变。保持生产 Swift target、服务端、版本及发布流程，未进入 Phase 6。

#### 2026-12-28 第二次 macOS 里程碑

**Phase 4–5 的 macOS 自动化通过。Phase 3 跨主机实机验收仍待执行，Phase 1 历史签名字节差异仍在。** 生产 daemon target、Swift 服务端、`binaryVersion`（1.5.5）、发布流程和黄金契约均未改动。未进入 Phase 6。

- 基线为 `origin/main@c921cbde4a470d9d1faf88ef0da40418d72d50c3`，[daemon contracts](https://github.com/zolazhou/Santty/actions/runs/52256787076) 的 Linux x86_64、aarch64 和 macOS 三项通过。两架构均运行 workspace 测试、musl release 静态链接与独立版本检查。macOS CI 只筛选 20 项。下表是本机在修复提交 `60d776d530be9beeb29bcb44274f70504000912e` 上的结果。
- macOS 27.3 (26C62) arm64，Swift 6.4.4，Cargo / rustc 1.98.0，hc 0.1.23，Neovim 0.13.0，Git 2.55.0，Python 3.14.7。夹具还使用系统 Git 2.54.0、Python 3.9.6。独立 worktree、空环境起步、临时 HOME、SANTTY_HOME、HC_SOCKET、数据目录和端口，Git 仅允许 file 协议。模型及托管平台 CLI 均用离线夹具。
- 按[交接文档](santtyd-macos-milestone-2.md)运行，无豁免扫描通过 54/54 RPC、7/7 通知。两个本机 Rust 二进制构建、指定三包 Clippy `-D warnings` 和 rustfmt 通过。隔离环境首次 Clippy 选到 1.90，依赖要求至少 1.91，指定 `RUSTUP_TOOLCHAIN=1.98.0` 后通过。额外 release 构建首次报告 rust-objcopy 找不到 libLLVM，仅在本机重建命令中设置 `DYLD_FALLBACK_LIBRARY_PATH="$(rustc --print sysroot)/lib"` 后无警告，重建前后各 58 项通过。

| 本机最终复跑 | 通过 | 失败 | 跳过或忽略 |
| --- | ---: | ---: | ---: |
| Cargo workspace（含离线三协议、Git、真实 Relay） | 33 | 0 | 0 |
| SwiftPM + `target/debug/santtyd` | 58 | 0 | 0 |
| SwiftPM 取消 `SANTTYD_BIN`，原 Swift 服务端对照 | 58 | 0 | 0 |
| SwiftPM + `target/release/santtyd`，额外复核 | 58 | 0 | 0 |
| 单独 `--filter GitProgressTests`，两种环境各跑一次 | 各 1 | 0 | 0 |

**失败与修复**。首轮 Rust 组 58/58，Swift 对照 57 通过、1 失败、0 跳过。`testExternalDaemonGitStatusAndStackedCommit` 已创建提交并返回 SHA，缺少 `actionFinished`。单独重跑 6 次均通过。Swift 服务端异步发送进度，客户端在回复先到时已移除回调。新增 stdio 用例让成功回复先于完成通知 50 ms，修复前失败。客户端现在等到真实完成通知再返回，成功回复后最多等 1 秒，超时保留提交结果，不合成通知或重试提交。原断言保留。Git UDS 用例改用 `TestDaemon` 和显式离线 Claude 路径，额外核对提交 SHA 与 `git rev-parse HEAD`。测试 daemon 显式使用自己目录下的 hc socket。

**覆盖核算**。依据 `swift test list` 与逐项通过记录核对，交接筛选的 Runtime、Mobile、Relay、Git、External、Corpus 分别为 23、11、4、13、6、1 项。设置 Rust 路径后，18 项调用外部 daemon，39 项为 Swift 本地逻辑、内嵌服务或 mock，1 项为语料与产物回读。Swift 对照按原测试设计使用 SwiftPM 构建的二进制或内嵌服务。新增乱序测试独立计数。

<details><summary>外部 Rust daemon 用例与证据（18 项）</summary>

`TestDaemon` 在设置 `SANTTYD_BIN` 时跳过内嵌构造，启动指定文件并检查 `daemon.hello` PID 与子进程相等。下表除标注 CLI 的两项外，其余 16 项使用此检查。两项 CLI 测试直接解析同一路径，分别验证 stdio 桥接和私有副本重启、更新前后的 PID。

| 套件 | 用例 |
| --- | --- |
| ExternalDaemonConformanceTests | `testExternalDaemonCLILifecycleAndStdioConnectBridge`（CLI）、`testExternalDaemonGitStatusAndStackedCommit`、`testExternalDaemonLiveRelayEndToEnd`、`testExternalDaemonMobileGatewayPairingWebSocketAndRevoke`、`testExternalDaemonSessionReplayWithOfflineACP`、`testExternalDaemonThreadsCorpusCrossReadWriteAndAttachments` |
| SanttyDaemonRuntimeTests | `testDaemonCLIMaintenanceCommandsStartStatusRestartUpdateStop`（CLI）、`testProvidersListDetectsHostBinariesAndManagedAdaptersOverRPC`、`testReadWorkspaceFileAndHostNeovimOpenRPCRoundTrip`、`testStdioConnectBridgeEndToEndWithDaemonServer`、`testUploadFetchAttachmentAndListWorkspaceFilesOverDaemonRPC` |
| MobileGatewayTests | `testAuthenticatedMobileEndpointsRPCAndPersistentHostIDAcrossRestarts`、`testBonjourDiscoveryMatchesDaemonIdentity`、`testHerdrBridgeTerminalStreamOverWebSocket`、`testServerManagedModelCatalogProbeAndFavoritesSyncAcrossClients`、`testWebSocketGatewayPairingAuthWorkspaceProjectionAndRevoke` |
| RelayTunnelTests | `testLiveCrossLanguageSwiftAndRustSanttyRelayEndToEnd` |
| GitWorkflowRuntimeTests | `testDaemonUnixSocketGitRPCEndToEndWithProgressStreaming` |

</details>

- **会话与 Git**。离线 ACP 重复发送同一 turnID，第二个客户端按 epoch/seq 增量回放，只出现一次回复，停止后仅存一轮。Git 覆盖已有仓库和首次提交，检查开始、结束进度、提交主题、HEAD 和干净工作区，测试 push 只到本地裸库。
- **回流**。各轮共用同一批 Cargo 导出物，Swift JSONDecoder 对照事件、关联枚举、session.ensure。AgentThreadStore 首次只读打开 Rust 新库并逐条比对两条线程，另查 v5、WAL、完整性 ok，库及 WAL/SHM 均 0600。Swift 黄金库经 Rust 读写后再用 Swift 只读和读写重开，验证 FTS5、Fork、置顶、模型收藏、附件、路径别名、UTF-8 截断及 v10 工作区只读观测。
- **传输**。压缩和未压缩密文逐字节匹配，Rust 严格验签、CryptoKit 互验及篡改、重放拒绝通过。固定输入两次 CryptoKit 签名字节仍不同，不能复现历史签名字节。Bonjour 回环检查 TXT 的 hid 和 v。真实隔离 hc 经 WS 检查空快照、终端创建与挂接、91×31 尺寸事件、输入输出标记、credit、detach 后存活及清理。本机 Relay 双流传输 64 KiB，重启 Relay 后固定公钥、Relay 主机 ID 与 daemon ID 保持一致。WS 和 Relay 均实测撤销后旧令牌被拒。
- **实机待验**。本轮没有 iPhone 与同网隔离 Linux 主机、已授权公网 WSS Relay 的联合实测证据。Bonjour 发现 Linux、扫码配对、LAN 直连读写、关闭 Wi-Fi 后蜂窝切流、同一身份和会话、事件连续性、输入去重及实机撤销后拒绝重连均保留待验。步骤见下方实机清单。

#### 历史里程碑

**2026-12-28 Linux Phase 5**。已实现 54/54 RPC、7/7 通知，CI 不再使用路由豁免。Linux `cargo test --locked --workspace` 共 33 通过、0 失败、0 忽略，指定三包 Clippy 和 rustfmt 通过。一次并行运行遇到系统盘 I/O 等待，三个隔离 daemon 启动超时。Linux 进程测试现遵循 TMPDIR，独立临时卷全量复跑通过，33 项也在系统盘串行通过，未放宽断言或启动时限。

- 追加托管 ACP、技能识别、ACP 和 Codex 计划事件、三种协议上下文和回合 token 用量的进程验证。测试还在回合中强制终止独立测试 daemon，验证重新启动后旧游标退回快照、中断标记和相同 turnID 去重。Phase 5 两种 musl 架构均已验证静态链接与独立 hello、drain、清理，aarch64 使用 QEMU。另用两套 release 静态产物分别执行全部 6 组进程测试。ARM64 首轮发现测试工具误把交错的会话列表当成单事件对象，按 method 区分后两架构均通过，保留了重复事件断言。
- Git 状态通过真实 UDS 对照 `git_status_fixture.json`，仅替换动态仓库根路径，零差异。真实临时仓库覆盖首次提交、重命名、二进制、冲突、分离 HEAD、分支前置条件、部分提交、失败钩子、取消、并发操作和失败重试。写作上下文和回合前后快照使用私有索引及对象目录，测试比较真实索引字节和对象清单。
- 本地裸仓库接收测试 push，Claude、Codex、Pi、gh、glab 使用离线子进程，覆盖生成、分支重名、PR 创建和复用、MR 创建、进度与取消。没有向托管平台发送测试请求。推送失败后保留已创建的提交，可从干净工作区重试。路由扫描和以上用例不能证明所有外部 CLI 版本、网络或设备行为一致。
- [第二次 macOS 里程碑交接](santtyd-macos-milestone-2.md) 包含全量外部二进制与 Swift 对照命令，以及跨主机真机清单。[Phase 5 的 macOS CI 子集](https://github.com/zolazhou/Santty/actions/runs/52255915914/job/161597842633) 通过 20 项、0 失败、0 跳过，包含外部 ACP 会话回放和 Git 进度。当时尚未执行完整 macOS 回归和 iPhone 门禁。

**2026-12-28 Linux Phase 4**。从 macOS 提交 `e0f0f73` 快进同步。修复 ACP 路径表达式编译超时，CI 改用 macOS 26 工具链，保留严格并发检查。[修复后的基线](https://github.com/zolazhou/Santty/actions/runs/52252503664) 三项通过。Linux 基线 Cargo 25 项，两个 musl 目标均验证静态链接、独立启动、hello、drain 和清理，aarch64 使用 QEMU。

本阶段 Cargo workspace 28 项通过，0 失败，0 忽略。每个线程由一个任务串行处理，连接持有订阅，SQLite v5 保留历史和增量事件。新增独立 daemon 和三类模拟子进程，覆盖并发 ensure、重复订阅、断线重放、审批、提问、模型和权限、切换与恢复、取消、进程故障、空闲回收和 drain。录制回放零差异，未调用付费服务。[Phase 4 CI](https://github.com/zolazhou/Santty/actions/runs/52254216279) 三项通过，当时仅保留 Git 豁免。以下首次 macOS 记录和命令保留作历史基线。

**2026-12-28 首次 macOS 回归，基线 `origin/main@179b9e1`。Phase 3 退出门禁仍未通过。** macOS 自动化已通过，缺少 iPhone 发现 Linux、扫码并经蜂窝网络切到 Relay 的实测。Rust 仅用于迁移验证。应用继续使用 Swift 服务端，未改生产 target、版本或发布流程。

| 阶段 | 已验证 | 仍待验收 |
| --- | --- | --- |
| 1 | 根 Cargo workspace、Linux Relay 镜像、54 RPC 和 7 通知 DTO、UDS、stdio、锁、drain、更新与重启。冻结压缩帧现已逐字节吻合 | CryptoKit 每次签名会随机化，原逐字节要求仍未满足 |
| 2 | Swift 写库 → Rust 修改 → Swift 只读及读写重开。Rust 新建 v5 库 → Swift 只读。FTS5、Fork、附件、模型目录、v10 只读观测、Neovim、模型探测 | 本轮所列双向样本全部通过 |
| 3 | Linux 既有集成测试，macOS 真实 Swift 客户端、Bonjour 回环、配对与撤销、设备持久化、本机 Relay 多路复用与重连、独立真实 `hc connect` | 真机跨主机发现、扫码、Wi-Fi → 蜂窝公网 WSS |
| 4 | Linux 三协议回放、会话运行时和事件订阅，50/54 RPC、6/7 通知 | macOS 全量外部测试 |
| 5 | Linux Git 工作流、回合差异和完整路由 | macOS 第二次里程碑终验 |
| 6 | 代码切换完成 | 发布与灰度状态见文首 |

移动端仅授权已接入的方法。管理和 drain 限同 UID 本机连接。更新命令支持本地文件、HTTPS 和回环 HTTP，使用 curl 下载并执行暂存文件检查版本，只能使用可信来源。

#### 回归结果与修复

macOS 27.3 arm64，Swift 6.4.4、Cargo 1.98.0、hc 0.1.23、Neovim 0.13.0。全部测试使用临时目录、独立 socket、数据目录和测试端口。以下各组有重叠，不累加。

| 验证 | 通过 | 失败 | 跳过 |
| --- | ---: | ---: | ---: |
| Cargo workspace，保留原 24 项并新增地址筛选 | 25 | 0 | 0 |
| 指定 ExternalDaemonConformanceTests，独立运行 | 4 | 0 | 0 |
| 设置 `SANTTYD_BIN` 的 SwiftPM 扩展集，含上面 4 项和 Rust 产物回读 | 25 | 0 | 0 |
| 同一 SwiftPM 筛选，未设置外部路径的 Swift 基线 | 25 | 0 | 0 |
| 在本机执行 CI 的 macOS Swift 子集 | 18 | 0 | 0 |

原生双二进制构建、指定三包 Clippy `-D warnings` 和三包 rustfmt 均通过。额外的 `cargo fmt --all -- --check` 报告 `SanttyRelay` 中 6 个未修改文件的既有格式差异。CI 脚本校验通过数量和跳过记录。托管环境不预设 hc，CI 未选真实 hc 及 6 项 Swift 本地辅助测试。完整回归须另跑下方命令，指定外部二进制时缺少 hc 或 Relay 会失败。

- **进程与权限**。首次四项运行在 Mobile 清理阶段挂起。采样显示子进程退出后 Foundation `waitUntilExit` 仍阻塞 Swift 执行器。共享 `TestDaemon` 用 `daemon.hello` 校验子进程 PID，限时等待终止，超时记录失败。仅结束测试拥有的进程。Mobile 独立 run 目录收紧至 0700，配置和数据库文件为 0600。
- **SQLite 与编码**。Rust 最后一个连接退出后删除 WAL/SHM，Apple SQLite 首次只读打开报错 14，Swift 两条记录都读成 nil。macOS 用 `SQLITE_FCNTL_PERSIST_WAL` 保留私有旁文件，新库启用与 Swift 一致的增量 auto-vacuum。先只读回读，再打开读写连接。对照大写 UUID、Apple 参考日秒、Unix 秒和毫秒、持久化线程的 `providerBindings` 对象与会话 DTO 的交替键值数组、关联值 enum 和 nil 省略。Rust 导出物缺失时反向校验失败。
- **文件和模型**。校验真实路径仍在工作区内，响应保留调用者标准化的 `/tmp` 路径，避免泄漏 `/private/tmp` 的别名差异。缺失文件省略 `file`，对齐 1–512 KiB 限制、前 8 KiB 二进制探测和 UTF-8 截断。修正 provider 顺序、托管适配器完整路径及内置 ACP 覆盖条件。验证 Swift 回读 `model-catalog.json`、双客户端收藏推送和 `workspace.json` v10 原子替换订阅，不创建工作区写锁。
- **Mobile**。`NWBrowser` 在回环发现 `_santty._tcp.local.`，检查 TXT 的 `hid` 与 `v=2`。筛除代理假地址、链路本地和失效接口，去重并优先 LAN，Relay 不混入直连列表。旧 `mobile-server.json` 和 Swift 已配对设备可用，新增设备跨重启保留 hostID、身份密钥及令牌验证能力，配置不含明文设备令牌。验证错误次数限制、一次性配对、撤销后拒绝重连。
- **Relay 与 Herdr**。本机真实 Rust Relay 接受 Swift 加密配对、双流 64 KiB 压缩数据往返，断开一流不影响另一流。仅重启测试 Relay，原设备令牌和固定公钥可重连同一 daemon。独立 `HC_SOCKET` 上通过 WS 验证真实终端输入、输出、91×31 resize、credit、事件快照与更新、detach 后仍存活，只清理本次终端。模拟丢失事件另验证 `lost` 与 Swift 一致地保留 live 状态、清除前台信息并记录原因。

#### Relay 字节验收

- [Apple CryptoKit](https://developer.apple.com/documentation/cryptokit/curve25519/signing/privatekey/signature%28for%3A%29) 明确说明 Ed25519 签名带随机性。固定种子和消息，CryptoKit 对挑战和握手摘要各签两次，两组内部字节均不同。CryptoKit 验证冻结签名、新签名及 dalek 签名，并拒绝篡改消息。Rust 保留 `verify_strict`，另测错误公钥、令牌和重放。随机签名可互验，无法由固定输入复现历史签名字节。未改黄金样本或放宽原门禁。
- [Apple Compression](https://developer.apple.com/documentation/compression/compression_zlib) 使用 RFC 1951 raw DEFLATE，压缩块没有唯一编码。冻结样本中 zlib-rs 级别 1–4 输出 78 字节，5–6 输出 79，7–9 均与 Apple 的 77 字节完全相同。Rust 选 7，新增压缩密文逐字节断言，保留解密与防篡改检查。签名消息、握手摘要、派生密钥、压缩及未压缩帧均吻合。此结论只覆盖固定向量，不保证任意输入或未来库版本的压缩输出相同。

#### 首次 macOS 回归复跑（历史筛选）

仓库根目录需 Rust、Python 3 和 Neovim。macOS 全集另需 Swift 和 hc。每次用新目录，保持 `SANTTY_VERIFY_RUST_ROUNDTRIP_DIR` 贯穿 Cargo 导出和 Swift 校验。仅执行 Cargo 时可不设置此变量。

```bash
set -euo pipefail
root=$(mktemp -d /tmp/santty.XXXXXX)
trap 'rm -rf "$root"' EXIT
unset SANTTY_DAEMON_SOCKET SANTTY_DAEMON_DATA_DIR
export SANTTY_HOME="$root/home" SANTTY_VERIFY_RUST_ROUNDTRIP_DIR="$root"
cargo build --locked -p santtyd -p santty-relay
cargo test --locked --workspace
cargo clippy --locked -p santtyd -p santty-daemon-proto -p santty-relay-proto --all-targets -- -D warnings
export SANTTYD_BIN="$PWD/target/debug/santtyd"
swift test --package-path Packages/SanttyAgentClient \
  --filter 'MobileGatewayTests|RelayTunnelTests|SanttyDaemonRuntimeTests.test(UploadFetch|StdioConnect|ProvidersList|DaemonCLI|ReadWorkspaceFile)|ProtocolCorpusExporterTests.testVerifyCommittedProtocolCorpus|ExternalDaemonConformanceTests.testExternalDaemon(CLILifecycle|ThreadsCorpus|MobileGateway|LiveRelay)' 2>&1 | tee "$root/swift.log"
test "$(grep -c '^Test Case .* passed (' "$root/swift.log")" -eq 25
! grep -q '^Test Case .* skipped' "$root/swift.log"
```

<details><summary>逐项结果（Cargo 25 项、Swift 25 项，均通过）</summary>

| Cargo 用例 | 结果 |
| --- | --- |
| `atomic_update_and_restart` | 通过 |
| `e2e::tests::swift_vectors` | 通过 |
| `end_to_end_multiplexing_and_credit_flow` | 通过 |
| `enums` | 通过 |
| `envelopes` | 通过 |
| `host_auth_rejects_missing_token_and_bad_signature` | 通过 |
| `host_supersede_replaces_stale_connection_cleanly` | 通过 |
| `lifecycle` | 通过 |
| `live_encrypted_relay` | 通过 |
| `mobile_pair_auth_and_revoke` | 通过 |
| `occupied_gateway_port_keeps_local_management_available` | 通过 |
| `offline_host_returns_503` | 通过 |
| `probe_provider_models_from_swift_transcripts` | 通过 |
| `replay_offline_provider_transcripts` | 通过 |
| `replay_pi_edits` | 通过 |
| `rpc` | 通过 |
| `server::mobile::tests::discover_loopback` | 通过 |
| `server::mobile::tests::pairing_addresses` | 通过 |
| `server::mobile::tests::swift_config_and_legacy_upgrade` | 通过 |
| `storage::neovim::tests::headless_open` | 通过 |
| `storage::threads::tests::schema_and_replay` | 通过 |
| `swift_frames` | 通过 |
| `swift_sqlite_and_files` | 通过 |
| `tunnel_frame_roundtrip_and_validation` | 通过 |
| `workspace_projection_is_read_only` | 通过 |

| SwiftPM 用例 | 本机 Rust 回归 | 本机 Swift 基线 | CI 脚本本机复跑 |
| --- | --- | --- | --- |
| `ExternalDaemonConformanceTests.testExternalDaemonCLILifecycleAndStdioConnectBridge` | 通过 | 通过 | 通过 |
| `ExternalDaemonConformanceTests.testExternalDaemonLiveRelayEndToEnd` | 通过 | 通过 | 通过 |
| `ExternalDaemonConformanceTests.testExternalDaemonMobileGatewayPairingWebSocketAndRevoke` | 通过 | 通过 | 通过 |
| `ExternalDaemonConformanceTests.testExternalDaemonThreadsCorpusCrossReadWriteAndAttachments` | 通过 | 通过 | 通过 |
| `MobileGatewayTests.testAuthenticatedMobileEndpointsRPCAndPersistentHostIDAcrossRestarts` | 通过 | 通过 | 通过 |
| `MobileGatewayTests.testBonjourDiscoveryMatchesDaemonIdentity` | 通过 | 通过 | 通过 |
| `MobileGatewayTests.testBonjourTXTRecordRoundTripAndEndpointClassification` | 通过 | 通过 | 未选 |
| `MobileGatewayTests.testHerdrBridgeParsesRealHerdrCoreJSONRPCEventStream` | 通过 | 通过 | 未选 |
| `MobileGatewayTests.testHerdrBridgeTerminalStreamOverWebSocket` | 通过 | 通过 | 未选 |
| `MobileGatewayTests.testMobileAuthStorePairingRateLimitAndRevoke` | 通过 | 通过 | 未选 |
| `MobileGatewayTests.testPersistentHostIDSurvivesRestartAndLegacyUpgrade` | 通过 | 通过 | 未选 |
| `MobileGatewayTests.testPrioritizeReachableHostAddressEntriesClassifiesInterfacesAndOrdersPhysicalFirst` | 通过 | 通过 | 未选 |
| `MobileGatewayTests.testPrioritizeReachableHostAddressesFiltersProxyTUNAndOrdersLANBeforeTailscale` | 通过 | 通过 | 未选 |
| `MobileGatewayTests.testServerManagedModelCatalogProbeAndFavoritesSyncAcrossClients` | 通过 | 通过 | 通过 |
| `MobileGatewayTests.testWebSocketGatewayPairingAuthWorkspaceProjectionAndRevoke` | 通过 | 通过 | 通过 |
| `ProtocolCorpusExporterTests.testVerifyCommittedProtocolCorpus` | 通过 | 通过 | 通过 |
| `RelayTunnelTests.testE2EHandshakeCompressionMITMAndReplayProtection` | 通过 | 通过 | 通过 |
| `RelayTunnelTests.testLiveCrossLanguageSwiftAndRustSanttyRelayEndToEnd` | 通过 | 通过 | 通过 |
| `RelayTunnelTests.testRelayURLNormalization` | 通过 | 通过 | 通过 |
| `RelayTunnelTests.testTunnelFrameRoundTripAndValidation` | 通过 | 通过 | 通过 |
| `SanttyDaemonRuntimeTests.testDaemonCLIMaintenanceCommandsStartStatusRestartUpdateStop` | 通过 | 通过 | 通过 |
| `SanttyDaemonRuntimeTests.testProvidersListDetectsHostBinariesAndManagedAdaptersOverRPC` | 通过 | 通过 | 通过 |
| `SanttyDaemonRuntimeTests.testReadWorkspaceFileAndHostNeovimOpenRPCRoundTrip` | 通过 | 通过 | 通过 |
| `SanttyDaemonRuntimeTests.testStdioConnectBridgeEndToEndWithDaemonServer` | 通过 | 通过 | 通过 |
| `SanttyDaemonRuntimeTests.testUploadFetchAttachmentAndListWorkspaceFilesOverDaemonRPC` | 通过 | 通过 | 通过 |

扩展集含 15 项外部 daemon 测试（External 4、Mobile 5、Relay 1、Runtime 5）、9 项 Swift 本地辅助测试和 1 项语料与反向回读。默认 Swift 基线不要求 Rust 导出物。未选表示不在 CI 筛选范围，未计为通过或跳过。

</details>

#### 实机验收步骤（待执行）

[下一轮实机操作与证据清单](santtyd-device-acceptance.md) 说明了如何隔离单网卡、核对两端以及安全清理。

1. Linux 端准备同一受信 LAN 的隔离测试主机及可从蜂窝网络访问的测试 WSS Relay。单独设置 `SANTTY_HOME`、`HC_SOCKET`、`XDG_RUNTIME_DIR`、`XDG_CONFIG_HOME`、`XDG_STATE_HOME`，清除继承的 daemon socket 和 data-dir 覆盖。用测试端口启用 Mobile，确认 Relay 已连接，再用 `santtyd mobile pair` 显示二维码。
2. iPhone 允许本地网络、相机和蜂窝数据。在同一 Wi-Fi 打开 Hosts → Add Host，确认自动发现测试 Linux 主机。用 Scan QR Code 配对，选 Auto (LAN First)，确认 Active Route 为局域网，在专用测试终端输出一个标记。
3. 排除 VPN 或 Tailscale 直连，在系统设置关闭 Wi-Fi。预期 Active Route 自动改为 Relay，原主机和终端可再次输入并输出新标记，无需重配或新增主机。记录路由、是否重连和标记结果，不分享二维码或令牌。恢复网络，只清理测试设备和进程。

#### 首次 macOS 回归后的 Linux 交接（历史）

- 本轮用 `cargo zigbuild --locked -p santtyd --target x86_64-unknown-linux-musl` 构建静态调试产物，在禁用网络的 Alpine 3.23 amd64 容器通过 version、start/status、stdio hello v2、Mobile 回环、restart、drain。此前 Linux 两架构静态构建见原记录。本轮未重跑原生 Linux 全套、aarch64 或远端 CI。合入后按 `.github/workflows/rust-contracts.yml` 重跑两架构 Cargo、musl release 和 `SanttyRelay/build.sh`。
- Phase 4 已移除五个会话相关豁免。运行 `python3 Scripts/check-protocol-parity.py --require-rust --allow-rust-missing git.` 通过 50 个 RPC 和 6 个通知。
- Phase 5 已实现四个 Git RPC 和 `git.progress`。运行 `python3 Scripts/check-protocol-parity.py --require-rust` 通过全部 54 个 RPC 和 7 个通知。保留真机待验项和签名字节差异。

## 1. 核心架构决策

1. **根目录 `Cargo.toml` Workspace，直接复用现有目录**
   - 仓库根目录新增 `Cargo.toml` 与 `Cargo.lock`，**不新建 `SanttyDaemonRust/`**。
   - **直接复用 `SanttyDaemon/`** 作为 Rust `santtyd` 二进制 crate（目前目录内仅有 `SanttyDaemonMain.swift` 一个文件；过渡期内将 `Project.swift` 中 Swift target 的 `sources` 收窄为 `["SanttyDaemon/SanttyDaemonMain.swift"]` 避免与 Rust 源码冲突，待 Phase 6 切换完成后删除 `SanttyDaemonMain.swift`）。
   - **保持 `SanttyRelay/` 原路径不动**，纳入根目录 Workspace 成员，并在 Phase 1 同步调整 `SanttyRelay/Dockerfile`、`docker-compose.yml` 与 `build.sh` 以兼容 Workspace 构建上下文。
   - 新增 `crates/` 存放共享纯 Rust 库：`crates/santty-relay-proto`（`SanttyRelay` 与 `SanttyDaemon` 共享）与 `crates/santty-daemon-proto`（全部 RPC / Notification / 持久化 DTO 与二进制帧）。
2. **单一服务端实现原则**
   - 不长期维护“macOS 用 Swift、Linux 用 Rust”双实现。最终 macOS 与 Linux 运行同一套 Rust `santtyd`；Swift 侧仅保留 `SanttyAgentClient` 给 macOS 与 iOS 客户端。
3. **Linux 优先开发模式（开发期零 macOS / 零 Swift 依赖）**
   - Phase 0 在 macOS 上一次性导出全量黄金样本 `contracts/corpus/` 并提交进仓库。
   - 之后在 **Linux 开发机上无需安装 Swift 或 macOS**，仅靠 `cargo test --workspace` + `Scripts/check-protocol-parity.py` 即可在毫秒级完成协议编解码回环、加密向量、SQLite v5 兼容、mDNS、Relay 联调和适配器差分回放验证；在关键里程碑回到 macOS（或 macOS CI）跑真实 Swift `SanttyDaemonClient` 黑盒终验。

---

## 2. 不可妥协的兼容性红线

### 2.1 协议表面（Protocol v2）
- 全部 **54 个 JSON-RPC 2.0 方法** + **7 个服务端推送通知**（`SanttyDaemonMethod`）
- Mobile HTTP/WS 网关：`GET /health`、`POST /pair`、`GET /ws`（Text JSON-RPC + Binary `HerdrBridgeFrame`）
- 9 字节小端 `HerdrBridgeFrame`（`u32 channel + u8 kind + u32 length`，`kind ∈ {0,1,2,3,5}`，最大 16 MiB）
- `santty-relay` 隧道帧与 1-RTT E2E 加密握手（`Ed25519 + X25519 + HKDF-SHA256 + ChaCha20-Poly1305`）
- mDNS / Bonjour 服务广告：`_santty._tcp.local.`，TXT 记录含 `hid=<hostID>`、`v=<protocolVersion>`
- CLI 兼容：`run` / `start` / `stop`（`--drain` / `--force` / `--timeout` / `--no-wait`）/ `restart` / `status`（`--json` / `--providers`）/ `update` / `connect`（`--connect`）/ `thread read` / `mobile <status|enable|disable|relay|pair|devices|revoke>` / `version` / `help`

### 2.2 磁盘数据表面（`~/.santty/` 零迁移兼容）
无缝读写现有用户数据，不要求清库、重新配对或数据迁移：
- `~/.santty/threads/threads.sqlite`：SQLite `WAL` + 外键 + `FTS5`，`PRAGMA user_version = 5`，目录 `0o700`、文件 `0o600`
- `~/.santty/threads/attachments/`：SHA-256 内容寻址图片附件，`0o700`
- `~/.santty/threads/model-catalog.json`：模型目录与收藏状态（原子写入）
- `~/.santty/run/mobile-server.json`：`0o600`，含持久化 `hostID`、`hostIdentitySeed`、已配对设备 SHA-256 哈希 Token、Relay 配置
- `~/.santty/run/santtyd.sock` & `santtyd.lock`：`flock` 单实例锁（PID 写入锁文件）
- `~/.santty/workspace/workspace.json`：v10 **只读**观测，绝不获取 `workspace.json.lock`、绝不写入
- `~/.santty/adapters/*/manifest.json`：只读扫描主机本地托管 ACP 适配器

### 2.3 已锁死的 5 个 Swift ↔ Rust 序列化陷阱
以下细节已从现行 Swift 源码核实，必须在 `crates/santty-daemon-proto` 封装为强类型基础组件，禁止在业务代码中手写散落的序列化逻辑：

| 陷阱点 | Swift 现行行为 | Rust 强制封装 |
| :--- | :--- | :--- |
| **JSON 中的 `Date`** | 全局使用默认 `JSONEncoder()`，编码为 **Apple Reference Date**（自 `2001-01-01T00:00:00Z` 起的浮点秒：`unix_secs - 978_307_200.0`） | `SwiftRefDate` 强类型 + serde 模块，统一按 Apple Reference Date 编解码 |
| **SQLite 与 `*AtMs` 时间** | SQLite 数值列存 Unix 秒（`timeIntervalSince1970` `REAL`）；`*AtMs` 字段存 Unix 毫秒（`i64`） | 严格区分 `SwiftRefDate` / `UnixSecsF64` / `UnixMsI64` 三种类型 |
| **`UUID` 大小写** | Swift `UUID.uuidString` / `Codable` 输出 **全大写**（`A1B2C3D4-...`），并作为 SQLite `threads.id` 主键做大小写敏感查询 | `SwiftUuid` 封装：反序列化兼容大小写，序列化与 SQLite 写入强制输出 **全大写** |
| **Swift 关联值 `enum`** | `PersistedTurnStatus`、`PersistedTimelineItem`、`AgentSessionEvent`、`AgentApprovalDecision`、`AgentQuestionResolution` 等采用 Swift 合成 `Codable` 格式（如 `{"completed":{"_0":"endTurn"}}` 或具名字段） | **禁止凭记忆手写 serde 属性**：所有 enum 变体必须进入 Golden Corpus，由自动化结构等价测试强制验收 |
| **空值、Base64 与权限** | `nil` 字段省略；普通 `Data` 用标准 Base64；Relay 密钥/seed 用无填充 `base64url`；敏感目录 `0o700`、文件 `0o600` | `Option` 统一 `skip_serializing_if = "Option::is_none"`；密钥使用独立 `base64url_nopad` helper；写盘后显式 `chmod` |

---

## 3. “零人工核对”四层自动化验证体系（适配 Linux 开发）

```mermaid
flowchart TB
    P0["Phase 0 (macOS 一次导出并提交)<br/>Swift ProtocolCorpusExporter -> contracts/corpus/"]
    L1["Layer 1 (Linux 日常: cargo test)<br/>Golden Corpus 严格结构回环 + Relay Crypto 确定性向量 + SQLite v5 兼容"]
    L2["Layer 2 (Linux 日常: cargo test + Python 脚本)<br/>方法表 1:1 静态扫描 + 离线 ACP/Codex/Pi/Git 差分回放 + 真实 santty-relay 联调"]
    L3["Layer 3 (macOS 里程碑 / CI)<br/>Rust 产物回流 Swift JSONDecoder & AgentThreadStore 交叉验证"]
    L4["Layer 4 (macOS 里程碑 / CI)<br/>SANTTYD_BIN=<rust> 跑完现有全套 Swift SanttyDaemonClient 黑盒集成测试"]
    P0 --> L1 --> L2 --> L3 --> L4
```

### 3.1 Linux 日常开发闭环（无需 macOS / 无需 Swift）
1. **Layer 1 — Golden Corpus 严格结构回环（`cargo test -p santty-daemon-proto`）**：
   - `contracts/corpus/` 中每一份由 Swift 导出的 JSON（全部 54 RPC 请求/响应、7 个通知、全部枚举变体、`mobile-server.json`、`model-catalog.json`、`workspace.json`）都会被 Rust：
     1. 反序列化为强类型 Rust struct；
     2. 重新序列化为 `serde_json::Value`；
     3. 与原始 Swift 黄金 JSON 的 `serde_json::Value` 做**递归严格等价断言**（键集合完全一致、null/省略一致、UUID 大写一致、浮点时间误差 `< 1e-6`、嵌套结构 100% 一致）。
   - `HerdrBridgeFrame` 与 `RelayE2E`（固定 seed/nonce 的 Ed25519 签名、X25519 密钥协商、HKDF、ChaCha20-Poly1305 密文）做逐字节二进制等价断言。
2. **Layer 1b — SQLite 真实库兼容测试（`cargo test -p santtyd`）**：
   - 复制提交在 `contracts/corpus/sqlite/threads.sqlite`（由 macOS Swift `AgentThreadStore` 真实写入）到临时目录，Rust 直接打开并断言：列表排序、FTS5 检索命中、加载全部 turns/bindings/forkOrigin、执行 fork/pin/save/delete 后字段与 schema 完整、且新库建表 DDL 与 `PRAGMA user_version = 5`、`journal_mode = wal` 完全一致。
3. **Layer 2a — 静态方法表漂移守卫（`python3 Scripts/check-protocol-parity.py`）**：
   - 纯 Python 脚本直接解析 `Packages/SanttyAgentClient/Sources/SanttyAgentClient/Daemon/SanttyDaemonProtocol.swift` 中的 `SanttyDaemonMethod` 常量与 Rust `santtyd` 路由表，在 Linux 上秒级拦截方法名遗漏或拼写偏差。
4. **Layer 2b — 离线录制差分回放（`cargo test -p santtyd`）**：
   - Phase 0 在 macOS 上用确定性 fake CLI（ACP / Codex / Pi NDJSON 录制流）和确定性 Git 夹具跑一遍现行 Swift `santtyd`，将归一化后的黄金事件流（`AgentSessionEvent` 序列）与黄金 Git 状态写入 `contracts/corpus/replay/`。
   - 在 Linux 上，Rust `santtyd` 直接跑同一份 fake CLI 与 Git 夹具，产出与 `contracts/corpus/replay/` 逐条自动 Diff，要求 **0 差异**。
5. **Layer 2c — Workspace 内真实 `santty-relay` 端到端测试**：
   - 由于 `SanttyRelay` 与 `SanttyDaemon` 在同一 Cargo Workspace，Linux 上 `cargo test` 可直接拉起真实 `santty-relay` 实例 + Rust `santtyd` + Rust E2E 测试客户端，端到端验证配对、认证、多路复用、断线重连和背压。

### 3.2 macOS 里程碑终验闭环（切回 macOS 或跑 macOS CI）
1. **Layer 3 — 反向回流验证（`Rust → Swift`）**：
   - Rust 导出重序列化 JSON 与新建的 `threads.sqlite` → Swift 测试用 `SanttyAgentClient` 的 `JSONDecoder` 和 `AgentThreadStore`（含 `loadSavedThreadReadOnly`）全部读回，断言 `Equatable` 完全相等。
2. **Layer 4 — 生产级 Swift 客户端黑盒一致性测试**：
   - 使用 `SANTTYD_BIN=/path/to/target/release/santtyd` 直接运行现有全部集成测试：
     - `SanttyDaemonRuntimeTests.swift`
     - `MobileGatewayTests.swift`
     - `RelayTunnelTests.swift`
     - `GitWorkflowRuntimeTests.swift`
   - 同一套真实 `SanttyDaemonClient` 测试全绿即代表 macOS App 与 iOS App 可无感切换。

---

## 4. 目标目录结构与 Cargo Workspace

```text
Santty/
├── Cargo.toml                         # Root Cargo Workspace
├── Cargo.lock                         # 统一锁文件
├── Project.swift                      # 过渡期收窄 SanttyDaemon sources 为 ["SanttyDaemon/SanttyDaemonMain.swift"]
├── contracts/
│   └── corpus/                        # Phase 0 由 Swift 导出并提交的黄金契约样本（Linux 离线验证基石）
│       ├── rpc/                       # 54 RPC req/resp + 7 notifications + error envelopes
│       ├── enums/                     # 所有关联值 enum 的穷举 case 样本
│       ├── binary/                    # HerdrBridgeFrame + RelayTunnelFrame + RelayE2E 确定性加密向量
│       ├── files/                     # mobile-server.json, model-catalog.json, workspace.json(v10), manifest.json
│       ├── sqlite/                    # Swift 真实写入的 threads.sqlite (v5) + 预期查询结果 JSON
│       └── replay/                    # ACP / Codex / Pi / Git 离线录制输入与 Swift 黄金输出
├── crates/
│   ├── santty-relay-proto/            # 共享：Relay 隧道帧 + Ed25519/X25519/HKDF/ChaCha20-Poly1305 E2E
│   └── santty-daemon-proto/           # 共享：JSON-RPC 包络 + 全量 DTO + SwiftRefDate/SwiftUuid + HerdrBridgeFrame
├── SanttyRelay/                       # 原路径保留：重构为 workspace member，依赖 santty-relay-proto
│   ├── Cargo.toml
│   ├── Dockerfile                     # 更新为 root context 构建 -p santty-relay
│   └── src/
├── SanttyDaemon/                      # 直接复用：Rust santtyd 二进制 crate（旧 SanttyDaemonMain.swift 在 Phase 6 删除）
│   ├── Cargo.toml
│   ├── SanttyDaemonMain.swift         # [过渡期保留，Phase 6 删除]
│   └── src/
│       ├── main.rs
│       ├── cli/                       # run/start/stop/restart/status/update/connect/thread/mobile
│       ├── server/                    # UDS + flock + JSON-RPC 路由 + 心跳 + drain
│       ├── storage/                   # rusqlite(bundled FTS5) + attachments + model-catalog + workspace reader
│       ├── mobile/                    # auth store + HTTP/WS 网关 + mdns-sd + outbound relay client
│       ├── herdr/                     # hc connect stdio 帧复用桥接
│       ├── runtime/                   # session manager + event replay buffer + providers + skills
│       ├── adapters/                  # acp / codex / pi / subscription monitor
│       ├── git/                       # git vcs engine + turn git tracker + workflow + PR/MR
│       └── platform/                  # login shell env + host neovim opener + posix perms
└── Scripts/
    ├── check-protocol-parity.py       # Swift SanttyDaemonMethod <-> Rust 路由表 1:1 校验
    └── build-santtyd-linux.sh         # Phase 6 切换为 Rust musl 静态构建
```

### 关键 Crate 选型（全部纯 Rust / 静态 `musl` 友好，无系统动态库依赖）
- **异步 & 网络**：`tokio`、`axum`（HTTP/WS 服务端）、`tokio-tungstenite` + `rustls`（出站 `santty-relay` WSS 客户端，采用 `ring` 后端，不依赖 OpenSSL）
- **密码学**：`ed25519-dalek`、`x25519-dalek`、`hkdf`、`sha2`、`chacha20poly1305`、`subtle`（与 `SanttyRelay` 复用）
- **SQLite + FTS5**：`rusqlite`（`features = ["bundled", "modern_sqlite"]`，编译期静态内嵌 SQLite + FTS5）
- **局域网自动发现（mDNS / Bonjour）**：`mdns-sd`（纯 Rust 实现 `_santty._tcp.local.` 注册与响应，不依赖 `avahi-daemon`，Linux & macOS 统一生效）
- **文件监听**：`notify`（Linux `inotify` / macOS `FSEvents`，用于 `workspace.json` 观测）
- **静态构建**：Linux 本机直接 `cargo build --release --target x86_64-unknown-linux-musl`（及 `aarch64-unknown-linux-musl` / `cargo-zigbuild`），CI 断言产物为 `statically linked`

---

## 5. 分阶段实施路线图与验收门禁

### Phase 0：契约冻结与黄金样本导出（在 macOS 上完成并提交，为 Linux 开发铺路）
- **执行环境**：macOS（一次性完成，产出提交 git）
- **交付物**：
  1. 在 `Packages/SanttyAgentClient/Tests/SanttyAgentClientTests/` 新增 `ProtocolCorpusExporter`，导出 `contracts/corpus/`（覆盖全部 54 RPC、7 通知、所有 enum 变体、二进制帧与 Relay E2E 确定性加密向量、真实 `threads.sqlite` v5、配置文件样本）。
  2. 为 `ACP` / `Codex` / `Pi` / `Git` 编写确定性离线夹具，用现行 Swift `santtyd` 跑出黄金事件流与状态快照存入 `contracts/corpus/replay/`。
  3. 改造 `SanttyDaemonRuntimeTests`、`MobileGatewayTests`、`RelayTunnelTests`、`GitWorkflowRuntimeTests` 支持 `SANTTYD_BIN` 外部二进制注入，并验证在当前 Swift `santtyd` 上 100% 通过。
  4. 收窄 `Project.swift` 中 `SanttyDaemon` 的 `sources` 为 `["SanttyDaemon/SanttyDaemonMain.swift"]`。
  5. 新增 `Scripts/check-protocol-parity.py`（支持校验 Swift `SanttyDaemonMethod` 与 Rust 路由表）。
- **退出门禁**：`contracts/corpus/` 提交入库；`swift test` 在现行 Swift `santtyd` 上全绿；`tuist generate --no-open` 无警告冲突。

---

### Phase 1：Root Cargo Workspace + 协议层 + Daemon 骨架（Linux 主战场开始）
> 2026-12-28 回归记录　已完成 macOS 自动化，签名字节的严格等价项未通过，见上文 Relay 字节验收。

- **执行环境**：Linux
- **交付物**：
  1. 建立根目录 `Cargo.toml` Workspace，成员包含 `crates/santty-relay-proto`、`crates/santty-daemon-proto`、`SanttyRelay`、`SanttyDaemon`。
  2. 从 `SanttyRelay` 抽出 `crates/santty-relay-proto` 并更新 `SanttyRelay/Dockerfile` / `docker-compose.yml` / `build.sh`（验证 `SanttyRelay` 既有测试与 Docker 构建全绿）。
  3. 在 `crates/santty-daemon-proto` 实现 `SwiftRefDate`、`SwiftUuid`、全量 DTO 与 `HerdrBridgeFrame`。
  4. 在 `SanttyDaemon/` 实现 CLI（`run` / `start` / `stop` / `restart` / `status` / `update` / `connect` / `--connect` / `version` / `help`）、`flock` 锁、UDS JSON-RPC 2.0 服务端、`daemon.hello`、`daemon.drain`、`daemon.heartbeat`。
- **退出门禁（Linux 全自动）**：
  - `cargo test -p santty-daemon-proto`：Layer 1 全部 RPC / Enum / 二进制帧 / Relay E2E 加密向量 100% 严格等价通过。
  - `cargo test -p santty-relay` 全绿。
  - UDS & `--connect` stdio 桥接集成测试全绿；`musl` 静态编译通过。

---

### Phase 2：持久化与只读观测层（数据兼容核心关）
> 2026-12-28 回归记录　本轮双向持久化及只读观测样本通过。

- **执行环境**：Linux
- **交付物**：
  1. `storage::thread_store`：`rusqlite`（bundled FTS5）完整实现 v5 DDL、WAL、FTS5 检索、置顶、删除、Fork、`session_events`、`0o700`/`0o600` 权限；实现 `thread.*` 全部 RPC 与 `santtyd thread read`。
  2. `storage::attachments`：`attachment.archiveImage`、`attachment.upload`、`attachment.get`。
  3. `storage::model_catalog`：`models.catalog`、`models.subscribe`、`models.probe`、`models.setFavorite`、`models.updateCache`、`models.updated`。
  4. `storage::workspace_snapshot`：只读解析 `workspace.json`（v10）+ `notify` 监听；实现 `workspace.snapshot`、`workspace.subscribe`、`workspace.listFiles`、`workspace.readFile`、`workspace.openInNeovim`。
- **退出门禁（Linux 全自动）**：
  - 直接加载 `contracts/corpus/sqlite/threads.sqlite` 的查询/FTS5/Fork/保存测试 100% 通过。
  - `workspace.json` 与 `model-catalog.json` 黄金样本测试 0 差异。

---

### Phase 3：Mobile 网关 + Linux mDNS 局域网发现 + Linux `santty-relay` + HerdrBridge
> 2026-12-28 回归记录　退出门禁待实机。macOS MobileGatewayTests 11/11、RelayTunnelTests 4/4，均无跳过。

> 里程碑价值：完成后 Linux 主机即成为 Mobile 一等公民——iOS 局域网自动发现 + 扫码/手动配对 + 自建 `santty-relay` 穿透 + Herdr 终端桥接全部打通。
- **执行环境**：Linux（+ iOS 实机联调）
- **交付物**：
  1. `mobile::auth_store`：100% 兼容 `~/.santty/run/mobile-server.json`（已有 `hostID`、`hostIdentitySeed`、已配对设备哈希 Token、Relay 配置）。
  2. `mobile::ws_server`：`GET /health`、`POST /pair`、`GET /ws`（Text + Binary）、本机 UDS 同 UID 校验的 `mobile.*` 管理 RPC、`mobile.endpoints`。
  3. **`mobile::mdns`**：使用 `mdns-sd` 广播 `_santty._tcp.local.`（TXT `hid=<hostID>`、`v=<protocolVersion>`），自动感知网卡变化，无需 `avahi-daemon`。
  4. **`mobile::relay_client`**：复用 `santty-relay-proto` + `tokio-tungstenite` + `rustls` 实现出站持久化 WSS 隧道、Ed25519 挑战认证、多路流复用、1-RTT E2E 握手与流控。
  5. **`herdr::bridge`**：`hc connect` stdio 帧桥接、`herdr.*` RPC、`herdr.event` 推送与 `HerdrBridgeFrame` 二进制透传。
  6. CLI `santtyd mobile <status|enable|disable|relay|pair|devices|revoke>`（`pair` 支持终端输出二维码，方便 Linux 直接扫码配对）。
- **退出门禁**：
  - Linux 上 `cargo test` 跑通真实 `santty-relay` 端到端隧道测试、mDNS 自环发现测试、Mobile 配对/WS/HerdrBridge 集成测试。
  - **首次 macOS 里程碑回归**：在 macOS 上跑 `SANTTYD_BIN=<rust>` 的 `MobileGatewayTests` + `RelayTunnelTests` 全绿；实机 iOS 局域网发现 Linux `santtyd` + 关闭 Wi-Fi 经 `santty-relay` 切流成功。

---

### Phase 4：Agent Runtime 与三套协议适配器（ACP / Codex / Pi）
> 2026-12-28 第二次 macOS 回归通过，含外部离线 ACP 双客户端增量回放与重复 turnID 去重。

- **执行环境**：Linux
- **交付物**：
  1. `runtime::manager` & `runtime::session`：会话生命周期、epoch/seq 增量订阅回放缓冲、审批/提问队列、provider 切换、idle 超时回收；实现 `sessions.*`、`session.*`、`turn.*`、`approval.respond`、`question.respond`。
  2. `providers.list`（含 `~/.santty/adapters/*/manifest.json`）、`LoginShellEnvironment`、`LocalSkillNameIndex`。
  3. `adapters::{acp, codex, pi, subscription_monitor}`。
- **退出门禁**：
  - Linux 上 `contracts/corpus/replay/` 三套适配器离线差分回放 **0 差异**。
  - `python3 Scripts/check-protocol-parity.py` 除 `git.*` 外全部对齐。

---

### Phase 5：Git 工作流引擎
> 2026-12-28 第二次 macOS 自动化通过。完整筛选、实际外部覆盖及客户端进度修复见本文开头。

- **执行环境**：Linux（+ macOS 全量终验）
- **交付物**：
  1. `git::{runner, vcs_engine, turn_tracker, workflow, change_request, text_gen}`。
  2. 实现 `git.status`、`git.generateCommitMessage`、`git.runStackedAction`、`git.cancelAction` 与 `git.progress` 推送。
- **退出门禁**：
  - Linux 上 Git 夹具离线差分测试 0 差异，`Scripts/check-protocol-parity.py` **54 RPC + 7 通知 100% 匹配**。
  - **macOS 全量黑盒终验**：`SANTTYD_BIN=<rust>` 跑通全部 4 个 Swift 集成测试套件（`SanttyDaemonRuntimeTests`、`MobileGatewayTests`、`RelayTunnelTests`、`GitWorkflowRuntimeTests`）+ Rust 产物回流 Swift `JSONDecoder` / `AgentThreadStore` 交叉校验 100% 通过。

---

### Phase 6：双端统一切换、打包发布与旧代码退役
- **执行环境**：Linux + macOS
- **交付物**：
  1. **Linux 打包**：更新 `Scripts/build-santtyd-linux.sh` 与 `mise.toml` 为 Rust 静态 musl 编译（`x86_64` + `aarch64`），删除 Swift Static Linux SDK 与 SQLite amalgamation 下载逻辑。
  2. **macOS 打包**：编译 Rust universal binary（`aarch64-apple-darwin` + `x86_64-apple-darwin` 经 `lipo` 合并），放入 `Santty.app/Contents/Helpers/santtyd`，接入 `mise run release:package` 完成 Developer ID 签名与公证。
  3. **平滑升级**：递增 `SanttyDaemonVersion.binaryVersion`，利用客户端 `autoDrainOnVersionMismatch` 自动排空旧 Swift `santtyd` 并替换为新 Rust `santtyd`。
  4. **旧代码清理**（经 1–2 个稳定版灰度无回归后）：
     - 删除 `SanttyDaemon/SanttyDaemonMain.swift` 与 `Project.swift` 中的 Swift `SanttyDaemon` target；
     - 将 macOS 端依赖 `InProcessAgentSessionService` 的测试迁至 mock 或临时 Rust `santtyd`；
     - 归档并移除 `SanttyAgentRuntime` 服务端模块，仅保留 `SanttyAgentClient` 给 macOS / iOS。

---

## 6. 长期防漂移规则（迁移后持续生效）

1. **任何协议变更必须同步更新 `contracts/corpus/`**：Swift 修改 DTO 或枚举后先重新导出 corpus，Rust CI 用黄金回环测试立即捕获不兼容变更。
2. **`Scripts/check-protocol-parity.py` 永久接入 CI**：保证 `SanttyDaemonMethod` 与 Rust 路由表零遗漏。
3. **双平台 CI 矩阵**：
   - **Linux Runner**：`cargo test --workspace` + `check-protocol-parity.py` + `x86_64`/`aarch64` musl 静态链接检查；
   - **macOS Runner**：编译 Rust `santtyd` → 运行全套 Swift `SanttyAgentClient` 黑盒一致性测试 + `SanttyTests`。

---

## 7. 切换到 Linux 之前的准备清单（Phase 0 已完成）

- [x] 实现 `ProtocolCorpusExporterTests` 并生成/提交 `contracts/corpus/`（22 份黄金契约样本，含 54 RPC + 7 通知 + 全枚举 + Relay E2E 加密向量 + SQLite v5 + 离线回放）
- [x] 新增 `ExternalDaemonConformanceTests` 支持 `SANTTYD_BIN` 外部二进制黑盒验证，基线全绿
- [x] 添加 `Scripts/check-protocol-parity.py`（支持 Linux 无 Swift 静态校验）
- [x] 收窄 `Project.swift` 中 `SanttyDaemon` 的 `sources` 为 `["SanttyDaemon/SanttyDaemonMain.swift"]`

完成后即可切到 Linux 机器，直接按 **Phase 1 → Phase 5** 纯 Rust 高速推进。
