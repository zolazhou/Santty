#!/usr/bin/env bash
set -euo pipefail

# Cross-compile zero-dependency static Linux santtyd binaries (x86_64 and/or aarch64)
# from macOS using Swift Static Linux SDK (musl) + embedded SQLite amalgamation (FTS5).
#
# Usage:
#   Scripts/build-santtyd-linux.sh [--arch x86_64|aarch64|all] [--toolchain <swift-bin>] [--output <dir>]
#
# Prerequisites (one-time on macOS):
#   1. Install an open-source Swift toolchain via mise (recommended) or swiftly:
#        mise install swift@6.4.3
#   2. Install the matching Static Linux SDK bundle from swift.org:
#        mise exec swift@6.4.3 -- swift sdk install <static-linux-sdk-url> --checksum <sha256>
#
# Environment overrides:
#   SWIFT_BIN                   Path to open-source swift binary (auto-detects mise / swiftly)
#   MISE_SWIFT_VERSION          Optional mise swift version pin (e.g. 6.4.3)
#   SQLITE_AMALGAMATION_URL     Override SQLite amalgamation zip URL
#   SQLITE_AMALGAMATION_SHA256  Optional SHA-256 verification override

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG_DIR="$ROOT_DIR/Packages/SanttyAgentRuntime"
SQLITE_CACHE_DIR="$ROOT_DIR/Vendor/sqlite-amalgamation"
AMALG_DST="$PKG_DIR/Sources/CSQLiteAmalgamation"
OUTPUT_DIR="$ROOT_DIR/build/santtyd-linux"
ARCH="all"
SWIFT_BIN="${SWIFT_BIN:-}"

SQLITE_VERSION_NUM="${SQLITE_VERSION_NUM:-3490100}"
SQLITE_YEAR="${SQLITE_YEAR:-2025}"
SQLITE_AMALGAMATION_URL="${SQLITE_AMALGAMATION_URL:-https://www.sqlite.org/${SQLITE_YEAR}/sqlite-amalgamation-${SQLITE_VERSION_NUM}.zip}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch)
      ARCH="$2"
      shift 2
      ;;
    --toolchain|--swift)
      SWIFT_BIN="$2"
      shift 2
      ;;
    --output)
      OUTPUT_DIR="$2"
      shift 2
      ;;
    -h|--help)
      sed -n '1,24p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

resolve_swift() {
  if [[ -n "$SWIFT_BIN" ]]; then
    echo "$SWIFT_BIN"
    return
  fi
  if command -v mise >/dev/null 2>&1; then
    local mise_spec="swift"
    if [[ -n "${MISE_SWIFT_VERSION:-}" ]]; then
      mise_spec="swift@${MISE_SWIFT_VERSION}"
    fi
    local mise_dir
    mise_dir="$(mise where "$mise_spec" 2>/dev/null || true)"
    if [[ -z "$mise_dir" ]]; then
      local latest_ver
      latest_ver="$(mise ls --installed swift 2>/dev/null | awk '{print $2}' | sort -V | tail -n 1 || true)"
      if [[ -n "$latest_ver" ]]; then
        mise_dir="$(mise where "swift@${latest_ver}" 2>/dev/null || true)"
      fi
    fi
    if [[ -n "$mise_dir" && -x "$mise_dir/usr/bin/swift" ]]; then
      echo "$mise_dir/usr/bin/swift"
      return
    fi
    if [[ -n "$mise_dir" && -x "$mise_dir/bin/swift" ]]; then
      echo "$mise_dir/bin/swift"
      return
    fi
  fi
  if command -v swiftly >/dev/null 2>&1; then
    local swiftly_swift
    swiftly_swift="$(swiftly which swift 2>/dev/null || true)"
    if [[ -n "$swiftly_swift" && -x "$swiftly_swift" ]]; then
      echo "$swiftly_swift"
      return
    fi
  fi
  if [[ -x "$HOME/.swiftly/bin/swift" ]]; then
    echo "$HOME/.swiftly/bin/swift"
    return
  fi
  command -v swift
}

SWIFT_CMD="$(resolve_swift)"
export PATH="$(dirname "$SWIFT_CMD"):$PATH"
echo "==> Using Swift: $SWIFT_CMD"
"$SWIFT_CMD" --version

AVAILABLE_SDKS="$("$SWIFT_CMD" sdk list 2>/dev/null || true)"
check_sdk() {
  local sdk_id="$1"
  if ! printf '%s\n' "$AVAILABLE_SDKS" | grep -Eq "^(${sdk_id}|.*static-linux.*)$"; then
    cat >&2 <<EOF

Error: Swift Static Linux SDK '$sdk_id' is not installed for $SWIFT_CMD.

Install open-source Swift + Static Linux SDK (one-time):
  1. Install open-source Swift via mise (isolated from Xcode):
       mise install swift@6.4.3
  2. Install the Static Linux SDK matching your Swift version:
       https://www.swift.org/documentation/articles/static-linux-getting-started.html
       "$SWIFT_CMD" sdk install <swift-VERSION_static-linux-*.artifactbundle.tar.gz> --checksum <sha256>
  3. Verify with:
       "$SWIFT_CMD" sdk list
EOF
    exit 1
  fi
}

prepare_sqlite_amalgamation() {
  mkdir -p "$SQLITE_CACHE_DIR"
  local zip_path="$SQLITE_CACHE_DIR/sqlite-amalgamation-${SQLITE_VERSION_NUM}.zip"
  local extract_dir="$SQLITE_CACHE_DIR/sqlite-amalgamation-${SQLITE_VERSION_NUM}"

  if [[ ! -f "$extract_dir/sqlite3.c" || ! -f "$extract_dir/sqlite3.h" ]]; then
    if [[ ! -f "$zip_path" ]]; then
      echo "==> Downloading SQLite amalgamation (${SQLITE_VERSION_NUM})..."
      curl -fsSL --retry 3 "$SQLITE_AMALGAMATION_URL" -o "$zip_path.tmp"
      if [[ -n "${SQLITE_AMALGAMATION_SHA256:-}" ]]; then
        local actual
        actual="$(shasum -a 256 "$zip_path.tmp" | awk '{print $1}')"
        if [[ "$actual" != "$SQLITE_AMALGAMATION_SHA256" ]]; then
          rm -f "$zip_path.tmp"
          echo "SQLite SHA-256 mismatch: expected $SQLITE_AMALGAMATION_SHA256, got $actual" >&2
          exit 1
        fi
      fi
      mv "$zip_path.tmp" "$zip_path"
    fi
    rm -rf "$extract_dir"
    unzip -q -o "$zip_path" -d "$SQLITE_CACHE_DIR"
  fi

  rm -rf "$AMALG_DST"
  mkdir -p "$AMALG_DST/include"
  cp "$extract_dir/sqlite3.c" "$AMALG_DST/sqlite3.c"
  cp "$extract_dir/sqlite3.h" "$AMALG_DST/include/sqlite3.h"
  cp "$extract_dir/sqlite3ext.h" "$AMALG_DST/include/sqlite3ext.h"
  cat > "$AMALG_DST/include/module.modulemap" <<'EOF'
module CSQLite {
    header "sqlite3.h"
    export *
}
EOF
}

build_arch() {
  local target_arch="$1"
  local sdk_id="${target_arch}-swift-linux-musl"
  check_sdk "$sdk_id"

  echo "==> Building static Linux santtyd ($sdk_id)..."
  SANTTY_EMBED_SQLITE=1 "$SWIFT_CMD" build \
    --package-path "$PKG_DIR" \
    --configuration release \
    --product santtyd \
    --swift-sdk "$sdk_id" \
    -Xlinker -s

  local bin_path
  bin_path="$(SANTTY_EMBED_SQLITE=1 "$SWIFT_CMD" build \
    --package-path "$PKG_DIR" \
    --configuration release \
    --product santtyd \
    --swift-sdk "$sdk_id" \
    -Xlinker -s \
    --show-bin-path)/santtyd"

  mkdir -p "$OUTPUT_DIR"
  local out_bin="$OUTPUT_DIR/santtyd-linux-${target_arch}"
  cp "$bin_path" "$out_bin"
  chmod 0755 "$out_bin"
  echo "==> Built: $out_bin ($(du -h "$out_bin" | awk '{print $1}'))"
  file "$out_bin" || true
}

prepare_sqlite_amalgamation

case "$ARCH" in
  x86_64)
    build_arch "x86_64"
    ;;
  aarch64|arm64)
    build_arch "aarch64"
    ;;
  all)
    build_arch "x86_64"
    build_arch "aarch64"
    ;;
  *)
    echo "Unsupported --arch '$ARCH' (expected x86_64, aarch64, or all)" >&2
    exit 1
    ;;
esac

echo "==> Done. Deploy to a Linux host with:"
echo "    Scripts/deploy-santtyd-linux.sh <user@host>"
