#!/usr/bin/env bash
# Run as the user owning an empty mountpoint inside a private mount namespace.
set -euo pipefail
if [[ $# != 2 || ( $1 != check && $1 != doctor && $1 != mount ) || $2 != /* ]]; then
    echo "Usage: $0 check|doctor|mount /absolute/empty/directory" >&2
    exit 2
fi
sdk_root="$(cd "$(dirname "$0")/../.." && pwd -P)"
binary="${MCPFS_BIN:-$sdk_root/.build/debug/swift-mcpfs-native}"
[[ -x "$binary" ]] || { echo "Build swift-mcpfs-native in the SDK root or set MCPFS_BIN." >&2; exit 1; }
if [[ $1 == mount ]]; then
    [[ $EUID -ne 0 && -r /dev/fuse && -w /dev/fuse && -x /usr/bin/fusermount3 ]] || {
        echo 'Run as a non-root user with access to /dev/fuse and fusermount3.' >&2
        exit 1
    }
    [[ -d $2 && ! -L $2 && -O $2 ]] || { echo 'Choose an owned directory.' >&2; exit 1; }
    if [[ $(findmnt -no PROPAGATION -T "$2") != private ]]; then
        echo 'Use a private mount namespace. See Examples/Docs/Linux.md.' >&2
        exit 1
    fi
fi
exec "$binary" "$1" "$2" \
    --server openai https://developers.openai.com/mcp --tools \
    --server learn https://learn.microsoft.com/api/mcp --tools
