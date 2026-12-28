#!/usr/bin/env python3
"""
Static protocol parity guard for Santty (`SanttyAgentClient` <-> `contracts/corpus` <-> Rust `santtyd`).

Zero external dependencies — runs identically on Linux and macOS without a Swift compiler.
Checks:
  1. Extracts every `SanttyDaemonMethod` constant (RPC methods & server notifications) from
     `Packages/SanttyAgentClient/Sources/SanttyAgentClient/Daemon/SanttyDaemonProtocol.swift`.
  2. Verifies 1:1 parity with `contracts/corpus/manifest.json` and `contracts/corpus/rpc/methods.json`.
  3. When Rust protocol/daemon sources exist (or when `--require-rust` is passed), extracts
     all RPC method & notification string literals from Rust (`crates/santty-daemon-proto/src`
     and `SanttyDaemon/src`) and verifies 1:1 parity (unless `--allow-rust-missing <prefix>` is
     passed during early migration phases).

Usage:
  python3 Scripts/check-protocol-parity.py
  python3 Scripts/check-protocol-parity.py --require-rust
  python3 Scripts/check-protocol-parity.py --require-rust --allow-rust-missing git. --allow-rust-missing session.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SWIFT_PROTOCOL = (
    REPO_ROOT
    / "Packages/SanttyAgentClient/Sources/SanttyAgentClient/Daemon/SanttyDaemonProtocol.swift"
)
CORPUS_MANIFEST = REPO_ROOT / "contracts/corpus/manifest.json"
CORPUS_METHODS = REPO_ROOT / "contracts/corpus/rpc/methods.json"
RUST_PROTO_SRC = REPO_ROOT / "crates/santty-daemon-proto/src"
RUST_DAEMON_SRC = REPO_ROOT / "SanttyDaemon/src"


def parse_swift_methods(path: Path) -> tuple[set[str], set[str]]:
    text = path.read_text(encoding="utf-8")
    enum_match = re.search(
        r"public\s+enum\s+SanttyDaemonMethod\s*\{(.*?)\n\}", text, re.DOTALL
    )
    if not enum_match:
        raise RuntimeError(f"Could not find `enum SanttyDaemonMethod` in {path}")
    body = enum_match.group(1)

    rpc_methods: set[str] = set()
    notifications: set[str] = set()
    for m in re.finditer(
        r'public\s+static\s+let\s+(\w+)\s*=\s*"([^"]+)"', body
    ):
        const_name, wire_name = m.group(1), m.group(2)
        if const_name.startswith("notify"):
            notifications.add(wire_name)
        else:
            rpc_methods.add(wire_name)
    return rpc_methods, notifications


def collect_rust_strings(root: Path) -> set[str]:
    found: set[str] = set()
    if not root.exists():
        return found
    for rs_file in root.rglob("*.rs"):
        text = rs_file.read_text(encoding="utf-8")
        for m in re.finditer(r'"([a-z][a-zA-Z0-9_]*\.[a-zA-Z0-9_.]+)"', text):
            found.add(m.group(1))
    return found


def diff_sets(label: str, expected: set[str], actual: set[str]) -> list[str]:
    errors: list[str] = []
    missing = sorted(expected - actual)
    extra = sorted(actual - expected)
    if missing:
        errors.append(f"[{label}] missing ({len(missing)}): {', '.join(missing)}")
    if extra:
        errors.append(f"[{label}] extra/unknown ({len(extra)}): {', '.join(extra)}")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description="Check Swift <-> Corpus <-> Rust protocol parity")
    parser.add_argument(
        "--require-rust",
        action="store_true",
        help="Fail if Rust protocol/daemon sources are absent",
    )
    parser.add_argument(
        "--allow-rust-missing",
        action="append",
        default=[],
        help="Prefix of methods temporarily allowed to be missing in Rust router during incremental phases",
    )
    args = parser.parse_args()

    errors: list[str] = []

    swift_methods, swift_notifs = parse_swift_methods(SWIFT_PROTOCOL)
    print(
        f"Swift SanttyDaemonMethod: {len(swift_methods)} RPC methods, "
        f"{len(swift_notifs)} notifications"
    )

    # 1. Check contracts/corpus/manifest.json
    version = None
    if not CORPUS_MANIFEST.exists():
        errors.append(f"Missing {CORPUS_MANIFEST.relative_to(REPO_ROOT)}")
    else:
        manifest = json.loads(CORPUS_MANIFEST.read_text(encoding="utf-8"))
        version = manifest["binaryVersion"]
        if f'let binaryVersion = "{version}"' not in SWIFT_PROTOCOL.read_text(encoding="utf-8"):
            errors.append(f"Swift binaryVersion differs from corpus version {version}")
        main_rs = RUST_DAEMON_SRC / "main.rs"
        if main_rs.exists() and f'const VERSION: &str = "{version}"' not in main_rs.read_text(encoding="utf-8"):
            errors.append(f"Rust VERSION differs from corpus version {version}")
        errors.extend(
            diff_sets("corpus/manifest rpcMethods", swift_methods, set(manifest.get("rpcMethods", [])))
        )
        errors.extend(
            diff_sets("corpus/manifest notifications", swift_notifs, set(manifest.get("notifications", [])))
        )
        for rel in manifest.get("files", []):
            file_path = REPO_ROOT / "contracts/corpus" / rel
            if not file_path.exists():
                errors.append(f"[corpus/manifest files] missing file: contracts/corpus/{rel}")

    # 2. Check contracts/corpus/rpc/methods.json
    if not CORPUS_METHODS.exists():
        errors.append(f"Missing {CORPUS_METHODS.relative_to(REPO_ROOT)}")
    else:
        methods_doc = json.loads(CORPUS_METHODS.read_text(encoding="utf-8"))
        hello = methods_doc.get("methods", {}).get("daemon.hello", {}).get("result", {})
        if version is not None and hello.get("binaryVersion") != version:
            errors.append(f"daemon.hello fixture differs from corpus version {version}")
        errors.extend(
            diff_sets("corpus/rpc/methods methods", swift_methods, set(methods_doc.get("methods", {}).keys()))
        )
        errors.extend(
            diff_sets(
                "corpus/rpc/methods notifications",
                swift_notifs,
                set(methods_doc.get("notifications", {}).keys()),
            )
        )

    # 3. Check Rust sources if present (or required)
    has_rust_proto = RUST_PROTO_SRC.exists()
    has_rust_daemon = RUST_DAEMON_SRC.exists()
    if args.require_rust and not (has_rust_proto and has_rust_daemon):
        errors.append(
            "Rust sources required (`crates/santty-daemon-proto/src` and `SanttyDaemon/src`) but not found."
        )
    elif has_rust_proto or has_rust_daemon:
        rust_strings = collect_rust_strings(RUST_PROTO_SRC) | collect_rust_strings(RUST_DAEMON_SRC)
        allowed_prefixes = tuple(args.allow_rust_missing)
        expected_methods = {
            m for m in swift_methods if not allowed_prefixes or not m.startswith(allowed_prefixes)
        }
        expected_notifs = {
            n for n in swift_notifs if not allowed_prefixes or not n.startswith(allowed_prefixes)
        }
        missing_rust_methods = sorted(expected_methods - rust_strings)
        missing_rust_notifs = sorted(expected_notifs - rust_strings)
        if missing_rust_methods:
            errors.append(
                f"[rust] missing RPC methods ({len(missing_rust_methods)}): {', '.join(missing_rust_methods)}"
            )
        if missing_rust_notifs:
            errors.append(
                f"[rust] missing notifications ({len(missing_rust_notifs)}): {', '.join(missing_rust_notifs)}"
            )
        print(
            f"Rust parity checked: {len(expected_methods) - len(missing_rust_methods)}/{len(expected_methods)} RPC methods, "
            f"{len(expected_notifs) - len(missing_rust_notifs)}/{len(expected_notifs)} notifications"
        )
    else:
        print("Rust sources not yet present (Phase 0 baseline mode); skipping Rust source check.")

    if errors:
        print("\nProtocol parity check FAILED:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print("Protocol parity check PASSED.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
