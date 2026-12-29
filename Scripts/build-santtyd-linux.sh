#!/usr/bin/env bash
set -euo pipefail

# Build static Linux santtyd and santty binaries. Linux defaults to the host architecture
# using Cargo. macOS cross-compiles both architectures with cargo-zigbuild and Zig.
# Usage: Scripts/build-santtyd-linux.sh [--arch x86_64|aarch64|all] [--output <dir>]
# Install each <arch>-unknown-linux-musl target via rustup. Native Linux needs musl-tools.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUTPUT_DIR="$ROOT_DIR/build/santtyd-linux"
HOST_OS="$(uname -s)"
ARCH="all"
if [[ "$HOST_OS" == Linux ]]; then
  ARCH="$(uname -m)"
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch) ARCH="$2"; shift 2 ;;
    --output) OUTPUT_DIR="$2"; shift 2 ;;
    -h|--help) sed -n '/^# Build/,/^$/p' "$0"; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

build_rust_arch() {
  local target="$1-unknown-linux-musl"
  local target_dir="${CARGO_TARGET_DIR:-$ROOT_DIR/target}"
  echo "==> Building static Linux santtyd ($target)..."
  local command=build
  if [[ "$HOST_OS" != Linux || "$1" != "$(uname -m)" ]]; then
    command=zigbuild
    # Zig rejects rustc's Cortex-A53 linker flag. Keep Zig for C and use rust-lld for the static link.
    if [[ "$1" == aarch64 ]]; then
      export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="${CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUSTFLAGS:-} -C linker=rust-lld"
    fi
  fi
  cargo "$command" --manifest-path "$ROOT_DIR/Cargo.toml" --locked --release \
    -p santtyd -p santty --target "$target" --target-dir "$target_dir"
  copy_binary "$1" "$target_dir/$target/release/santtyd"
  copy_binary "$1" "$target_dir/$target/release/santty"
}

copy_binary() {
  local target_arch="$1" bin_path="$2"
  mkdir -p "$OUTPUT_DIR"
  local out_bin="$OUTPUT_DIR/$(basename "$bin_path")-linux-${target_arch}"
  if ! file "$bin_path" | grep -Eq 'statically linked|static-pie linked'; then
    echo "Expected a static musl binary: $bin_path" >&2
    exit 1
  fi
  cp "$bin_path" "$out_bin"
  chmod 0755 "$out_bin"
  echo "==> Built: $out_bin ($(du -h "$out_bin" | awk '{print $1}'))"
  file "$out_bin" || true
}

case "$ARCH" in
  x86_64|amd64)
    build_rust_arch x86_64
    ;;
  aarch64|arm64)
    build_rust_arch aarch64
    ;;
  all)
    build_rust_arch x86_64
    build_rust_arch aarch64
    ;;
  *)
    echo "Unsupported --arch '$ARCH' (expected x86_64, aarch64, or all)" >&2
    exit 1
    ;;
esac

if [[ "$HOST_OS" == Linux ]]; then
  echo "==> Install locally with: Scripts/deploy-santtyd-linux.sh"
else
  echo "==> Deploy with: Scripts/deploy-santtyd-linux.sh <user@host>"
fi
