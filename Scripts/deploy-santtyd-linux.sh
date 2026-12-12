#!/usr/bin/env bash
set -euo pipefail

# Deploy a prebuilt static Linux santtyd binary to a remote Linux host via SSH.
# Automatically detects the remote CPU architecture (x86_64 / aarch64), uploads
# atomically to ~/.santty/bin/santtyd (0755), and verifies `santtyd --version`.
#
# Usage:
#   Scripts/deploy-santtyd-linux.sh <ssh-target> [--binary <path>] [--no-restart | --drain]

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BINARY_OVERRIDE=""
RESTART_MODE="restart"

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <ssh-target> [--binary <path>] [--no-restart | --drain]" >&2
  exit 1
fi

SSH_TARGET="$1"
shift

while [[ $# -gt 0 ]]; do
  case "$1" in
    --binary)
      BINARY_OVERRIDE="$2"
      shift 2
      ;;
    --no-restart)
      RESTART_MODE="none"
      shift
      ;;
    --drain)
      RESTART_MODE="drain"
      shift
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

REMOTE_ARCH="$(ssh -o BatchMode=yes -o ConnectTimeout=10 -- "$SSH_TARGET" 'uname -m')"
case "$REMOTE_ARCH" in
  x86_64|amd64)
    NORMALIZED_ARCH="x86_64"
    ;;
  aarch64|arm64)
    NORMALIZED_ARCH="aarch64"
    ;;
  *)
    echo "Unsupported remote architecture: $REMOTE_ARCH" >&2
    exit 1
    ;;
esac

LOCAL_BIN="${BINARY_OVERRIDE:-$ROOT_DIR/build/santtyd-linux/santtyd-linux-${NORMALIZED_ARCH}}"
if [[ ! -f "$LOCAL_BIN" ]]; then
  echo "Static Linux binary not found: $LOCAL_BIN" >&2
  echo "Build it first with: Scripts/build-santtyd-linux.sh --arch $NORMALIZED_ARCH" >&2
  exit 1
fi

echo "==> Deploying $LOCAL_BIN -> ${SSH_TARGET}:~/.santty/bin/santtyd ($NORMALIZED_ARCH)..."
ssh -o BatchMode=yes -o ConnectTimeout=10 -- "$SSH_TARGET" 'mkdir -p "$HOME/.santty/bin" && chmod 0700 "$HOME/.santty" "$HOME/.santty/bin"'

TMP_REMOTE=".santty/bin/.santtyd.upload.$$"
scp -o BatchMode=yes -o ConnectTimeout=10 -- "$LOCAL_BIN" "${SSH_TARGET}:${TMP_REMOTE}"

ssh -o BatchMode=yes -o ConnectTimeout=10 -- "$SSH_TARGET" "
  set -eu
  chmod 0755 \"\$HOME/${TMP_REMOTE}\"
  mv -f \"\$HOME/${TMP_REMOTE}\" \"\$HOME/.santty/bin/santtyd\"
  \"\$HOME/.santty/bin/santtyd\" --version
  if \"\$HOME/.santty/bin/santtyd\" status >/dev/null 2>&1; then
    case '${RESTART_MODE}' in
      restart)
        \"\$HOME/.santty/bin/santtyd\" restart
        ;;
      drain)
        \"\$HOME/.santty/bin/santtyd\" stop --drain --no-wait
        ;;
      none)
        echo 'Remote santtyd is running; run ~/.santty/bin/santtyd restart when ready.'
        ;;
    esac
  fi
"

echo "==> Deployed santtyd cleanly to $SSH_TARGET"
