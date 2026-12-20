#!/usr/bin/env bash
# Explicitly live. Run as a non-root user in a private mount namespace.
set -euo pipefail
demo_dir="$(cd "$(dirname "$0")" && pwd -P)"
export MCPFS_BIN="${MCPFS_BIN:-$demo_dir/../../.build/debug/swift-mcpfs-native}"
demo="$demo_dir/mount.sh"
[[ $EUID -ne 0 ]] || { echo "Run the live demo as a non-root user." >&2; exit 1; }
root="$(mktemp -d "$HOME/mcpfs-example.XXXXXXXX")"
mnt="$root/catalog"
mkdir -m 700 "$mnt"
pid=
cleanup() {
    if [[ -n $pid ]]; then
        kill -INT "$pid" 2>/dev/null || true
        wait "$pid" || true
    fi
    if mountpoint -q "$mnt"; then
        echo "Mount still present at $mnt. Inspect the broker diagnostics." >&2
        exit 1
    fi
    rmdir "$mnt" "$root"
}
trap cleanup EXIT
"$demo" check "$mnt"
"$demo" doctor "$mnt"
"$demo" mount "$mnt" &
pid=$!
for _ in {1..120}; do
    mountpoint -q "$mnt" && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.5
done
mountpoint -q "$mnt" || { echo "No live mount" >&2; exit 1; }
findmnt -no FSTYPE,OPTIONS -M "$mnt"
python3 - "$MCPFS_BIN" "$mnt" <<'PY'
import json, subprocess, sys
binary, root = sys.argv[1:]
def metadata(*args):
    return json.loads(subprocess.check_output([binary, *args], timeout=15))
result = metadata("search", root, "search", "--kind", "tool")
origins = set()
for hit in result["entries"]:
    item = metadata("inspect", hit["path"])
    if item != hit or item["kind"] != "tool":
        raise SystemExit("Inconsistent mounted metadata")
    origins.add(item["origin"])
if origins != {"openai", "learn"}:
    raise SystemExit("Expected search results from both mounted servers")
print("Read search and inspect metadata from both catalogs", len(result["entries"]))
PY
kill -INT "$pid"
status=0
wait "$pid" || status=$?
pid=
# The broker returns 130 for clean, requested cancellation.
[[ $status == 0 || $status == 130 ]] || exit "$status"
if mountpoint -q "$mnt"; then exit 1; fi
echo "Verified kernel mount and unmount"
