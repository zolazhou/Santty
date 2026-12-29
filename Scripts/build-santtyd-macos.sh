#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$HOME/.local/share/mise/shims:/opt/homebrew/bin:/usr/local/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
# Xcode's build environment can direct Cargo's C dependencies at the wrong architecture.
unset CFLAGS CXXFLAGS LDFLAGS
output="${1:-build/santtyd-macos/santtyd}"
profile=debug
targets=()
architectures="${ARCHS:-arm64 x86_64}"
if [[ "${CONFIGURATION:-Release}" == Release ]]; then
  profile=release
  targets+=(--release)
  architectures="arm64 x86_64"
fi
directories=()
for arch in $architectures; do
  case "$arch" in
    arm64) target=aarch64-apple-darwin ;;
    x86_64) target=x86_64-apple-darwin ;;
    *) echo "Unsupported macOS architecture: $arch" >&2; exit 1 ;;
  esac
  targets+=(--target "$target")
  directories+=("${CARGO_TARGET_DIR:-target}/$target/$profile")
done
cargo build --locked -p santtyd -p santty "${targets[@]}"
mkdir -p "$(dirname "$output")"
for name in santtyd santty; do
  destination="$output"
  identifier=daemon
  if [[ "$name" == santty ]]; then
    destination="$(dirname "$output")/santty"
    identifier=cli
  fi
  binaries=()
  for dir in "${directories[@]}"; do binaries+=("$dir/$name"); done
  tmp="$(mktemp "$destination.XXXXXX")"
  trap 'rm -f "$tmp"' EXIT
  lipo -create "${binaries[@]}" -output "$tmp"
  chmod 755 "$tmp"
  if [[ "${CODE_SIGNING_ALLOWED:-YES}" != NO ]]; then
    codesign --force --options runtime --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --identifier "${PRODUCT_BUNDLE_IDENTIFIER:-dev.santty.local}.$identifier" "$tmp"
    codesign --verify --strict "$tmp"
  fi
  mv -f "$tmp" "$destination"
done
