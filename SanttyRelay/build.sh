#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
exec docker build -f SanttyRelay/Dockerfile -t santty-relay "$@" .
