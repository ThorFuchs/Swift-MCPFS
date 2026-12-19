#!/usr/bin/env bash
# Synthetic broker controls. No kernel mount, FUSE device or external helper.
set -euo pipefail
PACK=$(cd -- "$(dirname -- "$0")" && pwd -P)
[[ $# = 1 && $(uname -s) = Linux && $(id -u) != 0 ]]
ROOT=$(cd -- "$1" && pwd -P)
python3 -B "$PACK/prepare.py" verify --repo "$ROOT"
cd "$ROOT/Experimental/MCPFilesystemMountBroker"
BIN=$(mktemp -d)
trap 'rm -f -- "$BIN/broker-controls" "$BIN/helper-signal-witness"; rmdir -- "$BIN"' EXIT
set -x
uname -sm
cc --version
python3 --version
git --version
for name in broker-controls helper-signal-witness
do
  cc -std=c11 -O2 -Wall -Wextra -Werror -I Sources/CMCPFSMountBroker/include \
    Sources/CMCPFSMountBroker/Broker.c "Tools/$name.c" -o "$BIN/$name"
done
sha256sum "$BIN/broker-controls" "$BIN/helper-signal-witness"
timeout 120 "$BIN/broker-controls"
timeout 180 python3 -B Tools/qualify-helper-signals.py "$BIN/helper-signal-witness"
python3 -B "$PACK/prepare.py" verify --repo "$ROOT"
