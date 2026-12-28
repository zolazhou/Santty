# `santtyd` Rust 迁移与 Linux 一等公民路线图

> 目标：将 `santtyd` 统一迁移到单一 Rust 实现，同时服务 **Linux（静态 musl 单文件，一等公民，且支持直接在 Linux 上完成主开发）** 与 **macOS（`Santty.app/Contents/Helpers/santtyd`）**；在不破坏现有 `Santty`（macOS）、`SanttyiOS`、`santty` CLI、`santty-relay` 与 `hc` 协议和本地数据的前提下，通过**全自动化契约与差分验证体系**保障协议一致、数据兼容，彻底避免人工核对。

---

### 当前实现与验收范围

Rust 二进制仍用于迁移验证。Swift 继续提供应用内的 `santtyd`，版本和发布脚本保持不变。请在独立的 `SANTTY_HOME` 中验证 Rust 版本，避免与正在运行的 Swift 进程共用套接字和数据。

| 阶段 | 已在 Linux 验证 | 仍待验收 |
| --- | --- | --- |
| 1 | 根 Cargo workspace、Relay 镜像、54 个 RPC 和 7 个通知的 DTO 样本、UDS、stdio 和生命周期 | Relay 的签名与压缩输出存在下述字节差异 |
| 2 | SQLite v5 读写、FTS5、Fork、附件、模型目录、v10 只读投影、Neovim 和模型探测 | Swift 反向读取 Rust 写入的数据 |
| 3 | 配对与撤销、WebSocket、mDNS 回环、真实 Relay 多路复用与重连、模拟 hc 的二进制帧和事件 | macOS 黑盒、真实 hc 和 iOS 切网 |
| 4 | ACP、Codex、Pi 文本回合的离线事件流和 Pi 编辑差异 | 会话管理、订阅、审批、提问、取消、用量监测、空闲回收和 provider 切换 |
| 5–6 | 保留现有 Swift 实现 | Git 工作流、最终一致性验证、打包、发布及灰度后退役 |

路由静态检查目前覆盖 35/54 个 RPC、4/7 个通知。CI 对 Phase 4–5 尚未接入的前缀使用脚本自带的临时豁免。全量命令仍会报告缺失的方法。移动端按已接入的方法授权，管理操作和 drain 仅限同 UID 本机连接。更新命令支持本地文件、HTTPS 和回环地址 HTTP。下载使用 curl，版本检查会执行暂存文件，只应指定可信来源。

Relay 测试逐字节核对签名消息、握手摘要、派生密钥和未压缩密文。Swift 样本签名和 Rust 签名均通过严格验签，字节不同。压缩帧分别解密并比对明文。原始样本保持不变，逐字节验收仍未完成。

在仓库根目录运行 Linux 验证，需安装 Rust、Python 3 和 Neovim。静态构建还需要 musl 工具链。

```bash
cargo test --locked --workspace
python3 Scripts/check-protocol-parity.py --require-rust
SanttyRelay/build.sh
```

`.github/workflows/rust-contracts.yml` 包含两种架构的原生静态构建及 macOS 外部进程测试。现阶段只有 `ExternalDaemonConformanceTests` 读取 `SANTTYD_BIN`。在 macOS 上执行已接入的用例可使用以下命令。

```bash
cargo build --locked -p santtyd -p santty-relay
SANTTYD_BIN="$PWD/target/debug/santtyd" swift test \
  --package-path Packages/SanttyAgentRuntime \
  --filter 'ExternalDaemonConformanceTests.testExternalDaemon(CLILifecycle|ThreadsCorpus|MobileGateway|LiveRelay)'
```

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
   - 纯 Python 脚本直接解析 `Packages/SanttyAgentRuntime/Sources/SanttyAgentClient/Daemon/SanttyDaemonProtocol.swift` 中的 `SanttyDaemonMethod` 常量与 Rust `santtyd` 路由表，在 Linux 上秒级拦截方法名遗漏或拼写偏差。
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
  1. 在 `Packages/SanttyAgentRuntime/Tests/SanttyAgentRuntimeTests/` 新增 `ProtocolCorpusExporter`，导出 `contracts/corpus/`（覆盖全部 54 RPC、7 通知、所有 enum 变体、二进制帧与 Relay E2E 确定性加密向量、真实 `threads.sqlite` v5、配置文件样本）。
  2. 为 `ACP` / `Codex` / `Pi` / `Git` 编写确定性离线夹具，用现行 Swift `santtyd` 跑出黄金事件流与状态快照存入 `contracts/corpus/replay/`。
  3. 改造 `SanttyDaemonRuntimeTests`、`MobileGatewayTests`、`RelayTunnelTests`、`GitWorkflowRuntimeTests` 支持 `SANTTYD_BIN` 外部二进制注入，并验证在当前 Swift `santtyd` 上 100% 通过。
  4. 收窄 `Project.swift` 中 `SanttyDaemon` 的 `sources` 为 `["SanttyDaemon/SanttyDaemonMain.swift"]`。
  5. 新增 `Scripts/check-protocol-parity.py`（支持校验 Swift `SanttyDaemonMethod` 与 Rust 路由表）。
- **退出门禁**：`contracts/corpus/` 提交入库；`swift test` 在现行 Swift `santtyd` 上全绿；`tuist generate --no-open` 无警告冲突。

---

### Phase 1：Root Cargo Workspace + 协议层 + Daemon 骨架（Linux 主战场开始）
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
