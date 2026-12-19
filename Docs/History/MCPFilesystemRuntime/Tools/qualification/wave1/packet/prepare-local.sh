#!/usr/bin/env bash
# No network, native run, FUSE, or change to the original checkout.
set -euo pipefail
PACK=$(cd -- "$(dirname -- "$0")" && pwd -P)
BASE=$(cd -- "$(dirname -- "$1")" && pwd -P)/$(basename -- "$1")
PARENT=$(cd -- "$2" && pwd -P)
cd "$PACK"
sha256sum --quiet -c SHA256SUMS
python3 -B prepare.py import --repo "$BASE" --output "$PARENT/Swift-MCP-SDK"
python3 -Bu offline.py --repo "$PARENT/Swift-MCP-SDK"
printf 'CANDIDATE=%s\n' "$PARENT/Swift-MCP-SDK"
