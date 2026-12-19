#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Builds the DocC documentation of one library with warnings as errors, using
# the toolchain's docc (no plugin dependency).
#
# Usage: Scripts/docs.sh [target|all] [output-dir]
#   target      default: all (every library that this platform builds)
#   output-dir  default: .build/docs
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
requested=${1:-all}
output=${2:-$root/.build/docs}
docc=$(command -v docc || echo "$(dirname "$(command -v swift)")/docc")

targets=(MCPFilesystem MCPFilesystemHost MCPFilesystemSDK)
if [ "$(uname -s)" = Linux ]; then
  targets+=(MCPFilesystemLinux MCPFilesystemMountBroker MCPFilesystemRuntime)
fi
[ "$requested" = all ] || targets=("$requested")

for target in "${targets[@]}"; do
  symbols=$output/symbol-graphs/$target
  rm -rf "$symbols" && mkdir -p "$symbols"
  swift build --target "$target" \
    -Xswiftc -emit-symbol-graph -Xswiftc -emit-symbol-graph-dir -Xswiftc "$symbols" \
    -Xswiftc -symbol-graph-minimum-access-level -Xswiftc public
  # Keep only this target's graphs: other modules are documented on their own.
  find "$symbols" -name '*.symbols.json' ! -name "$target.symbols.json" ! -name "$target@*.symbols.json" -delete
  "$docc" convert "$target/Sources/$target/$target.docc" \
    --fallback-display-name "$target" --fallback-bundle-identifier "com.github.thorfuchs.$target" \
    --additional-symbol-graph-dir "$symbols" \
    --output-path "$output/$target.doccarchive" \
    --warnings-as-errors
  echo "Documentation: $output/$target.doccarchive"
done
