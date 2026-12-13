#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Fresh exact-source build in the already admitted ARM64 image. No pull/install.
set -euo pipefail
if [[ $# != 5 || $3 != --host-window-confirmed || $4 != --physical-storage-confirmed || $5 != --graph-window-confirmed ]]; then
    echo 'Usage: bash build-runtime.sh CHECKOUT RUN_PARENT --host-window-confirmed --physical-storage-confirmed --graph-window-confirmed' >&2
    exit 2
fi
PACK=$(cd -- "$(dirname -- "$0")" && pwd -P)
SRC=$(cd -- "$1" && pwd -P)
RUN_PARENT=$(cd -- "$2" && pwd -P)
IMAGE=sha256:8de5836a932c720614d413ea552bbfcb640dd263a11f1dd44ac1110964d5e443
BASE=sha256:23d9b28ad97fb1cf1999edc3a0cb265ee915ed42299a9344e7173d5a6d2b05f4
[[ $(id -u) != 0 && $(uname -m) = aarch64 ]]
[[ "$PACK" != *,* && "$SRC" != *,* && "$RUN_PARENT" != *,* ]]
[[ "$RUN_PARENT/" != "$SRC/"* && "$SRC/" != "$RUN_PARENT/"* ]]
[[ "$RUN_PARENT/" != "$PACK/"* && "$PACK/" != "$RUN_PARENT/"* ]]
[[ -z $(docker ps -q) ]]
(cd "$PACK" && sha256sum -c SHA256SUMS)
[[ $(docker image inspect "$IMAGE" --format '{{.Id}} {{.Os}}/{{.Architecture}}') = "$IMAGE linux/arm64" ]]
[[ $(docker image inspect "$IMAGE" --format '{{index .Config.Labels "org.thorfuchs.fs02d.base"}}') = "$BASE" ]]
docker run --rm --pull=never --network bridge --cpus=2 --memory=8g --memory-swap=8g \
  --cap-drop=ALL --security-opt=no-new-privileges --pids-limit=512 \
  --user "$(id -u):$(id -g)" -e HOME=/tmp -e GIT_OPTIONAL_LOCKS=0 \
  --mount "type=bind,source=$PACK,target=$PACK,readonly" \
  --mount "type=bind,source=$SRC,target=$SRC,readonly" \
  --mount "type=bind,source=$RUN_PARENT,target=$RUN_PARENT" \
  --workdir "$PACK" --entrypoint /bin/bash "$IMAGE" \
  -c 'exec python3 -B build.py build --checkout "$1" --run-parent "$2" --host-window-confirmed --physical-storage-confirmed --graph-window-confirmed' \
  _ "$SRC" "$RUN_PARENT"
