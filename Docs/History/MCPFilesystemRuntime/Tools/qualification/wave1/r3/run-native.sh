#!/usr/bin/env bash
# W1 R3 on the exact R1 qualification image, explicit operator authorization. No host install/mount.
set -euo pipefail
if [[ $# -lt 4 || $# -gt 5 || $3 != --host-window-confirmed || $4 != --graph-window-confirmed || ( $# = 5 && $5 != --quiet-policy-confirmed ) ]]; then
  echo 'Usage: bash run-native.sh CANDIDATE RUN_PARENT --host-window-confirmed --graph-window-confirmed [--quiet-policy-confirmed]' >&2; exit 2
fi
PACK=$(cd -- "$(dirname -- "$0")" && pwd -P)
SRC=$(cd -- "$1" && pwd -P); RUN_PARENT=$(cd -- "$2" && pwd -P)
QUIET=${5:-}
IMAGE=sha256:a56214cbbd2fb97d8b76547f5c47976f7de81f398c1905ab760d3b90ce883fc6
[[ $(id -u) != 0 && $(uname -m) = aarch64 ]] || { echo "run-native.sh: requires a non-root user on aarch64" >&2; exit 2; }
[[ "$PACK" != *,* && "$SRC" != *,* && "$RUN_PARENT" != *,* ]]
[[ "$RUN_PARENT/" != "$SRC/"* && "$SRC/" != "$RUN_PARENT/"* && "$RUN_PARENT/" != "$PACK/"* && "$PACK/" != "$RUN_PARENT/"* ]]
RUNNING=$(docker ps -q)
[[ -z "$RUNNING" ]]
(cd "$PACK" && sha256sum -c SHA256SUMS && python3 -B native.py selftest && python3 -B prepare.py verify --repo "$SRC")
[[ $(docker image inspect "$IMAGE" --format '{{.Id}} {{.Os}}/{{.Architecture}}') = "$IMAGE linux/arm64" ]]
docker run --rm --pull=never --network none --read-only --tmpfs /tmp:rw,nosuid,nodev,size=128m \
  --cap-drop=ALL --security-opt=no-new-privileges --user "$(id -u):$(id -g)" -e HOME=/tmp \
  --entrypoint /bin/bash "$IMAGE" -ec '
    printf "%s  %s\n" e54699c60c2fe0936dbfab15934d3b6a097385c505d0b5cb4c9c8aa36df8b5f3 /usr/bin/curl | sha256sum -c -
    /usr/bin/curl --version
    swift --version
  '
docker run --rm --pull=never --network bridge --cpus=2 --memory=8g --memory-swap=8g \
  --cap-drop=ALL --security-opt=no-new-privileges --pids-limit=512 --user "$(id -u):$(id -g)" \
  -e HOME=/tmp -e GIT_OPTIONAL_LOCKS=0 -e MCPFS_W1_IMAGE="$IMAGE" \
  --mount "type=bind,source=$PACK,target=$PACK,readonly" \
  --mount "type=bind,source=$SRC,target=$SRC,readonly" \
  --mount "type=bind,source=$RUN_PARENT,target=$RUN_PARENT" \
  --workdir "$PACK" --entrypoint /bin/bash "$IMAGE" -c '
    set -euo pipefail
    COMPAT=$(mktemp -d /tmp/mcpfs-w1-cc-XXXXXX)
    if ! command -v cc >/dev/null 2>&1; then
      CLANG=$(command -v clang || true); [[ -n "$CLANG" ]] || CLANG="$(dirname "$(readlink -f "$(command -v swift)")")/clang"
      test -x "$CLANG"; ln -s "$(readlink -f "$CLANG")" "$COMPAT/cc"; export PATH="$COMPAT:$PATH"
    fi
    CC=$(readlink -f "$(command -v cc)")
    test "$(sha256sum "$CC" | cut -d" " -f1)" = "4e728469f9e60e201cb9e29860837a90857aea0edffa897246ca61ce378c714a"
    test "$(sha256sum /usr/bin/curl | cut -d" " -f1)" = "e54699c60c2fe0936dbfab15934d3b6a097385c505d0b5cb4c9c8aa36df8b5f3"
    printf "int main(void) { return 0; }\n" | cc -x c -std=c11 -O2 -Wall -Wextra -Werror -o "$COMPAT/probe" -
    "$COMPAT/probe"; echo CC_BRIDGE_PASS
    args=(run --repo "$1" --run-parent "$2" --host-window-confirmed --graph-window-confirmed)
    if [[ -n "$3" ]]; then args+=("$3"); fi
    exec python3 -B native.py "${args[@]}"
  ' _ "$SRC" "$RUN_PARENT" "$QUIET"
