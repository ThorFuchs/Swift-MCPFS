#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Private runtime closure from the same immutable build image. No new build.
set -euo pipefail
[[ $# = 2 ]] || { echo 'Usage: bash stage-runtime.sh BUILD_RUN EMPTY_STAGE_DIR' >&2; exit 2; }
PACK=$(cd -- "$(dirname -- "$0")" && pwd -P)
BUILD=$(cd -- "$1" && pwd -P)
STAGE=$(cd -- "$2" && pwd -P)
IMAGE=sha256:8de5836a932c720614d413ea552bbfcb640dd263a11f1dd44ac1110964d5e443
BASE=sha256:23d9b28ad97fb1cf1999edc3a0cb265ee915ed42299a9344e7173d5a6d2b05f4
[[ $(id -u) != 0 && $(uname -m) = aarch64 ]]
[[ "$PACK" != *,* && "$BUILD" != *,* && "$STAGE" != *,* ]]
[[ "$BUILD/" != "$STAGE/"* && "$STAGE/" != "$BUILD/"* ]]
[[ "$PACK/" != "$STAGE/"* && "$STAGE/" != "$PACK/"* ]]
[[ -z $(docker ps -q) ]]
(cd "$PACK" && sha256sum -c SHA256SUMS)
[[ $(docker image inspect "$IMAGE" --format '{{.Id}} {{.Os}}/{{.Architecture}}') = "$IMAGE linux/arm64" ]]
[[ $(docker image inspect "$IMAGE" --format '{{index .Config.Labels "org.thorfuchs.fs02d.base"}}') = "$BASE" ]]
docker run --rm --pull=never --network none --cpus=2 --memory=2g --memory-swap=2g \
  --cap-drop=ALL --security-opt=no-new-privileges --pids-limit=256 \
  --user "$(id -u):$(id -g)" -e HOME=/tmp -e GIT_OPTIONAL_LOCKS=0 \
  --mount "type=bind,source=$PACK,target=$PACK,readonly" \
  --mount "type=bind,source=$BUILD,target=$BUILD,readonly" \
  --mount "type=bind,source=$STAGE,target=$STAGE" \
  --workdir "$PACK" --entrypoint /bin/bash "$IMAGE" \
  -c 'exec python3 -B physical.py stage --build-run "$1" --stage "$2" --image-id "$3" --base-image-id "$4"' \
  _ "$BUILD" "$STAGE" "$IMAGE" "$BASE"
