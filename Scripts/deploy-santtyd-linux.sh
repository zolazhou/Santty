#!/usr/bin/env bash
set -euo pipefail

# Install the matching prebuilt binary locally on Linux or via SSH.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BINARY_OVERRIDE=""
RESTART_MODE="restart"
SSH_TARGET=""

usage() {
  echo "Usage: $0 [ssh-target] [--binary <path>] [--no-restart | --drain]"
  echo "On Linux, omit ssh-target to install locally under SANTTY_HOME (default ~/.santty)."
}

if [[ $# -gt 0 && "$1" != -* ]]; then
  [[ -n "$1" ]] || { usage >&2; exit 1; }
  SSH_TARGET="$1"
  shift
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --binary)
      [[ -n "${2:-}" ]] || { usage >&2; exit 1; }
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

if [[ -n "$SSH_TARGET" ]]; then
  ARCH="$(ssh -o BatchMode=yes -o ConnectTimeout=10 -- "$SSH_TARGET" 'uname -m')"
elif [[ "$(uname -s)" == Linux ]]; then
  ARCH="$(uname -m)"
else
  usage >&2
  exit 1
fi
case "$ARCH" in
  x86_64|amd64)
    NORMALIZED_ARCH="x86_64"
    ;;
  aarch64|arm64)
    NORMALIZED_ARCH="aarch64"
    ;;
  *)
    echo "Unsupported architecture: $ARCH" >&2
    exit 1
    ;;
esac

LOCAL_BIN="${BINARY_OVERRIDE:-$ROOT_DIR/build/santtyd-linux/santtyd-linux-${NORMALIZED_ARCH}}"
CLI_BIN="$ROOT_DIR/build/santtyd-linux/santty-linux-${NORMALIZED_ARCH}"
if [[ -z "$BINARY_OVERRIDE" && ! -f "$CLI_BIN" ]]; then
  echo "Missing Linux CLI: $CLI_BIN" >&2
  exit 1
fi
if [[ ! -f "$LOCAL_BIN" ]]; then
  echo "Static Linux binary not found: $LOCAL_BIN" >&2
  echo "Build it first with: Scripts/build-santtyd-linux.sh --arch $NORMALIZED_ARCH" >&2
  exit 1
fi

if [[ -z "$SSH_TARGET" ]]; then
  # A Santty pane may inherit the socket of a different installation.
  unset SANTTY_DAEMON_SOCKET SANTTY_DAEMON_DATA_DIR
  export SANTTY_HOME="${SANTTY_HOME:-$HOME/.santty}"
  BIN_DIR="$SANTTY_HOME/bin"
  DEST="$BIN_DIR/santtyd"
  echo "==> Installing $LOCAL_BIN -> $DEST ($NORMALIZED_ARCH)..."
  (umask 077 && mkdir -p "$BIN_DIR")
  if [[ -z "$BINARY_OVERRIDE" ]]; then
    STAGED="$(mktemp "$BIN_DIR/.santty.XXXXXXXX")"
    trap 'rm -f -- "$STAGED"' EXIT
    install -m 0755 "$CLI_BIN" "$STAGED"
    "$STAGED" --help >/dev/null
    mv -fT -- "$STAGED" "$BIN_DIR/santty"
  fi
  STAGED="$(mktemp "$BIN_DIR/.santtyd.XXXXXXXX")"
  trap 'rm -f -- "$STAGED"' EXIT
  cp -- "$LOCAL_BIN" "$STAGED"
  chmod 0755 "$STAGED"
  "$STAGED" --version
  mv -fT -- "$STAGED" "$DEST"
  trap - EXIT

  if [[ "$RESTART_MODE" != none ]] && "$DEST" status >/dev/null 2>&1; then
    case "$RESTART_MODE" in
      restart) "$DEST" restart ;;
      drain) "$DEST" stop --drain --no-wait ;;
    esac
  fi
  echo "==> Installed santtyd at $DEST"
  exit 0
fi

echo "==> Deploying $LOCAL_BIN -> ${SSH_TARGET}:~/.santty/bin/santtyd ($NORMALIZED_ARCH)..."
ssh -o BatchMode=yes -o ConnectTimeout=10 -- "$SSH_TARGET" 'mkdir -p "$HOME/.santty/bin" && chmod 0700 "$HOME/.santty" "$HOME/.santty/bin"'

if [[ -z "$BINARY_OVERRIDE" ]]; then
  TMP_CLI=".santty/bin/.santty.upload.$$"
  scp -o BatchMode=yes -o ConnectTimeout=10 -- "$CLI_BIN" "${SSH_TARGET}:${TMP_CLI}"
  ssh -o BatchMode=yes -o ConnectTimeout=10 -- "$SSH_TARGET" "chmod 0755 '${TMP_CLI}' && mv -fT '${TMP_CLI}' .santty/bin/santty"
fi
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
