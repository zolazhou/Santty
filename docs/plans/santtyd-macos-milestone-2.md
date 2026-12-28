# 给 macOS Agent 的第二次里程碑终验任务

请在 macOS 上完成 Santty 的第二次里程碑全量黑盒终验。先读 `AGENTS.md` 和完整的 `docs/plans/santtyd-rust-roadmap.md`，检查工作区和最新 Santty daemon contracts 工作流，安全快进到包含 Phase 4 和 Phase 5 的 `origin/main`。有本地改动或分叉时保留原工作区，使用独立 worktree。检查实际 SHA 并记录工具版本。发现失败请定位、修复并重跑，保留失败记录。

## 自动化验证

使用独立目录、临时 socket、测试数据库、端口和 Git 仓库，确认 Swift 测试子进程使用自己的 HOME、SANTTY_HOME 和 HC_SOCKET。只允许离线模拟模型、托管平台 CLI 和本地裸仓库。不要触碰用户 daemon、账户、历史、Herdr 终端或真实远端。需要 Swift、Cargo、Python 3、Git、Neovim、hc 和本机可执行的 Relay。缺少依赖时补齐后再测。下面的命令在仓库根目录用 Bash 执行。临时目录仅用于本次验收，日志勿提交。

```bash
set -euo pipefail
root=$(mktemp -d /tmp/sm2.XXXXXX)
chmod 700 "$root"
unset SANTTY_DAEMON_SOCKET SANTTY_DAEMON_DATA_DIR SANTTYD_BIN SANTTY_EXPORT_CORPUS
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export SANTTY_HOME="$root/home" HC_SOCKET="$root/core.sock"
export SANTTY_VERIFY_RUST_ROUNDTRIP_DIR="$root/roundtrip"
mkdir -m 700 "$SANTTY_HOME" "$SANTTY_VERIFY_RUST_ROUNDTRIP_DIR"
git rev-parse HEAD
swift --version
cargo --version
for bin in hc nvim git python3; do command -v "$bin"; done
python3 Scripts/check-protocol-parity.py --require-rust
cargo build --locked -p santtyd -p santty-relay
cargo test --locked --workspace 2>&1 | tee "$root/cargo.log"
cargo clippy --locked -p santtyd -p santty-daemon-proto -p santty-relay-proto --all-targets -- -D warnings
cargo fmt -p santtyd -p santty-daemon-proto -p santty-relay-proto -- --check
export SANTTYD_BIN="$PWD/target/debug/santtyd"
test -x "$SANTTYD_BIN"
filter='SanttyDaemonRuntimeTests|MobileGatewayTests|RelayTunnelTests|GitWorkflowRuntimeTests|ExternalDaemonConformanceTests|ProtocolCorpusExporterTests.testVerifyCommittedProtocolCorpus'
swift test --package-path Packages/SanttyAgentRuntime --filter "$filter" 2>&1 | tee "$root/rust-server.log"
unset SANTTYD_BIN
export SANTTY_HOME="$root/baseline" HC_SOCKET="$root/baseline.sock"
mkdir -m 700 "$SANTTY_HOME"
swift test --package-path Packages/SanttyAgentRuntime --filter "$filter" 2>&1 | tee "$root/swift-server.log"
for log in "$root/rust-server.log" "$root/swift-server.log"; do
  test "$(grep -c '^Test Case .* passed (' "$log")" -eq 58
  if grep -q '^Test Case .* skipped' "$log"; then exit 1; fi
done
```

- 两轮各预期 58 项，分别为 23、11、4、13、6 和 1 项。按实际用例清单对账，不能隐藏失败或把跳过算作通过。部分 Swift 测试会自行实例化内存服务或 MockDaemonAdapter，单独列出实际命中外部 Rust 二进制的测试及证据。重点核对新增离线 ACP 会话回放、Git 进度和提交结果，必要时补充外部测试。
- 保持 Cargo 导出目录贯穿两轮。核对 Swift JSONDecoder 和 AgentThreadStore 回读、SQLite v5 WAL 首次只读打开、双向写入、模型和附件、路径别名、压缩帧逐字节对照、严格验签与拒绝篡改。CryptoKit 历史签名字节仍有随机性，不改黄金样本，不放宽断言。
- 确认真实隔离 hc、Bonjour、WS、Relay 重连和撤销均执行。核对 Linux 两架构 CI，不能用托管 CI 代替完整验收。

## iPhone 与 Linux 跨主机验收

与用户协同，在隔离的 Linux Rust daemon 实例上启用测试用 LAN 服务和已授权的公网 WSS Relay。仅使用临时配对身份。iPhone 在同一 Wi-Fi 下经 Bonjour 发现正确 Linux 主机，扫码配对，确认直连读写和主机身份。关闭 Wi-Fi 后验证蜂窝网络经公网 Relay 恢复同一身份和会话，检查事件连续性、无重复输入、设备撤销及拒绝重连。记录脱敏证据。无法进行实测时明确保留待验，不得用模拟器或回环替代。仅清理本次创建的进程、测试身份和临时文件。

将环境、SHA、通过/失败/跳过数量、修复、交叉校验和实机证据写回路线图，汇报仍有的差异。保持生产 target、binaryVersion、发布流程、Swift 服务端和黄金契约不变。不要进入 Phase 6。
