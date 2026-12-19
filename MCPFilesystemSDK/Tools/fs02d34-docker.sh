#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Explicit operator admission; reuse the previously qualified local tool image.
# No package install, no host mutation, no credentials or Docker socket mounted.
set -euo pipefail
IMAGE=sha256:8de5836a932c720614d413ea552bbfcb640dd263a11f1dd44ac1110964d5e443
BASE=sha256:23d9b28ad97fb1cf1999edc3a0cb265ee915ed42299a9344e7173d5a6d2b05f4
PARENT_HEAD=073af7f74f5876c5704d72ac8e3f044e3ac13258
PARENT_TREE=a42e95360ff5a25fef86dbe5cd41a76fabc7bfb8
usage() { echo 'Usage: fs02d34-docker.sh MODE CHECKOUT RUN_PARENT HEAD TREE [--host-window-confirmed --physical-storage-confirmed [--graph-window-confirmed]]' >&2; exit 2; }
[[ $# -ge 5 ]] || usage
MODE=$1; SRC=$(cd "$2" && pwd -P); PARENT=$(cd "$3" && pwd -P); HEAD=$4; TREE=$5
shift 5
[[ $HEAD =~ ^[0-9a-f]{40}$ && $TREE =~ ^[0-9a-f]{40}$ ]] || usage
case "$MODE" in
preflight) [[ $# = 0 ]] || usage; NET=none; ARGS=();;
build) [[ $# = 3 && $1 = --host-window-confirmed && $2 = --physical-storage-confirmed && $3 = --graph-window-confirmed ]] || usage; NET=bridge; ARGS=(--execute "$@");;
isolated|faults|mount) [[ $# = 2 && $1 = --host-window-confirmed && $2 = --physical-storage-confirmed ]] || usage;;
*) usage;;
esac
[[ $(uname -m) = aarch64 && $(id -u) != 0 ]]
[[ ${SRC##*/} = Swift-MCP-SDK && -d "$SRC/.git" && ! -L "$SRC/.git" && "$SRC" != *,* && "$PARENT" != *,* ]]
[[ "$PARENT" != "$SRC" && "$PARENT/" != "$SRC/"* && "$SRC/" != "$PARENT/"* ]]
[[ $(git -C "$SRC" rev-parse HEAD) = "$HEAD" && $(git -C "$SRC" rev-parse 'HEAD^{tree}') = "$TREE" ]]
[[ $(git -C "$SRC" rev-parse 'HEAD^') = "$PARENT_HEAD" && $(git -C "$SRC" rev-parse "$PARENT_HEAD^{tree}") = "$PARENT_TREE" ]]
[[ -z $(GIT_OPTIONAL_LOCKS=0 git -C "$SRC" status --porcelain --untracked-files=all) ]]
[[ $(docker image inspect "$IMAGE" --format '{{.Id}} {{.Os}}/{{.Architecture}}') = "$IMAGE linux/arm64" ]]
[[ $(docker image inspect "$IMAGE" --format '{{index .Config.Labels "org.thorfuchs.fs02d.base"}}') = "$BASE" ]]
[[ -z $(docker ps -q) ]]
for PROC in Runner.Worker Runner.Listener; do
    set +e; pgrep -x "$PROC"; result=$?; set -e
    [[ $result = 1 ]] || { echo 'HOST HOLD: runner active or probe failed' >&2; exit 2; }
done
awk '/MemAvailable:/ {found=1; if ($2 < 8388608) exit 2} END {if(!found) exit 2}' /proc/meminfo
df -Pk "$PARENT" | awk 'NR==2 {found=1; if($4 < 16777216) exit 2} END {if(!found) exit 2}'
targets=$(findmnt -rn -o TARGET)
if grep '^/tmp/mcpfs-fs02b-' <<<"$targets"; then echo 'HOST HOLD: residual FUSE mount' >&2; exit 2; fi
if [[ $MODE = preflight || $MODE = build ]]; then
    [[ ! -e "$PARENT/run-001" && ! -L "$PARENT/run-001" ]]
    LOG=$(mktemp "$PARENT/$MODE-outer.XXXXXX.log")
    printf '%s\n' "$IMAGE" > "$LOG.image-id"
    set +e
    docker run --rm --pull=never --network "$NET" --cpus=2 --memory=8g --memory-swap=8g \
        --cap-drop=ALL --security-opt=no-new-privileges --pids-limit=1024 \
        --user "$(id -u):$(id -g)" -e HOME=/tmp -e GIT_OPTIONAL_LOCKS=0 \
        --mount "type=bind,source=$SRC,target=/source/Swift-MCP-SDK,readonly" \
        --mount "type=bind,source=$PARENT,target=/qualification" \
        --entrypoint /bin/bash "$IMAGE" -c '
            set -euo pipefail
            python3 --version; git --version; swift --version
            cd /source/Swift-MCP-SDK
            exec python3 -B Experimental/MCPFilesystemSDK/Tools/qualify-fs02d.py \
                --checkout /source/Swift-MCP-SDK --head "$1" --tree "$2" \
                --run-dir /qualification/run-001 "${@:3}"
        ' _ "$HEAD" "$TREE" "${ARGS[@]}" 2>&1 | tee "$LOG"
    STATUS=("${PIPESTATUS[@]}")
    set -e
    printf 'CONTAINER_EXIT=%s\nTEE_EXIT=%s\n' "${STATUS[0]}" "${STATUS[1]}" | tee "$LOG.exit"
    [[ ${STATUS[0]} = 0 && ${STATUS[1]} = 0 ]]
    if [[ $MODE = preflight ]]; then grep -Fx FS02D_PREFLIGHT_ONLY "$LOG"
    else grep -Fx 'FS02D34_BUILD_PASS; isolated transport matrix not run' "$LOG"; fi
    exit 0
fi
BUNDLE="$PARENT/run-001/native-bundle"
[[ -d "$BUNDLE" && ! -L "$BUNDLE" && -f "$BUNDLE/ARTIFACT-SHA256SUMS" ]]
(cd "$BUNDLE" && sha256sum -c ARTIFACT-SHA256SUMS)
python3 -B - "$BUNDLE/source-receipt.json" "$HEAD" "$TREE" <<'PY'
import json, sys
from pathlib import Path
r = json.loads(Path(sys.argv[1]).read_text())
assert r['head'] == sys.argv[2] and r['tree'] == sys.argv[3] and r['pinCount'] == 27
assert r['transportMatrix'] == ['inprocess', 'stdio', 'http-json', 'http-sse']
assert r['d34Reviewed'] == '9c9c775878f29e0ca75350ece9f6bdd16e05cde1'
assert r['faultMatrix'] == ['interrupt', 'loss', 'eof']
assert r['sdkBase'] == '073af7f74f5876c5704d72ac8e3f044e3ac13258'
assert r['sdkBaseTree'] == 'a42e95360ff5a25fef86dbe5cd41a76fabc7bfb8'
assert r['d34R1'] == '777d42ea793b8cb47310454ee08bc286215db728'
assert r['httpTransportBlob'] == 'b70dac7a3f8ad2b902989c912b1d4fbb8881a58c'
assert r['httpResponseWriterBlob'] == '6b0f023f119b6db038779f077d50d397b6c39021'
PY
cmp "$BUNDLE/transport_matrix.py" "$SRC/Experimental/MCPFilesystemSDK/Tools/transport_matrix.py"
cmp "$BUNDLE/lifecycle_matrix.py" "$SRC/Experimental/MCPFilesystemSDK/Tools/lifecycle_matrix.py"
cmp "$BUNDLE/qualification_support.py" "$SRC/Tools/Qualification/RemoteLinux/qualification_support.py"
for FILE in run-fs02b-mount.py sdk_fixture_contract.py; do
    cmp "$BUNDLE/$FILE" "$SRC/Experimental/MCPFilesystemLinux/Tools/$FILE"
done
OUT=$(mktemp -d "$PARENT/$MODE-XXXXXX")
echo "EVIDENCE_DIR=$OUT"
(cd "$BUNDLE" && sha256sum ARTIFACT-SHA256SUMS) > "$OUT/artifact-manifest.sha256"
if [[ $MODE = isolated ]]; then
    # The source, SDK scratch, dependency checkouts and original product paths
    # are not mounted here. Loopback is private to this network-none container.
    set +e
    docker run --rm --pull=never --network none --cpus=2 --memory=4g --memory-swap=4g \
        --cap-drop=ALL --security-opt=no-new-privileges --pids-limit=1024 \
        --user "$(id -u):$(id -g)" -e HOME=/tmp \
        --mount "type=bind,source=$BUNDLE,target=/artifact,readonly" \
        --mount "type=bind,source=$OUT,target=/evidence" \
        --entrypoint /usr/bin/python3 "$IMAGE" -B /artifact/transport_matrix.py \
        --bundle /artifact --output /evidence/matrix --phase selftest 2>&1 | tee "$OUT/outer.log"
    STATUS=("${PIPESTATUS[@]}")
    set -e
    printf 'CONTAINER_EXIT=%s\nTEE_EXIT=%s\n' "${STATUS[0]}" "${STATUS[1]}" | tee "$OUT/outer.exit"
    [[ ${STATUS[0]} = 0 && ${STATUS[1]} = 0 ]]
    grep -Fx 'FS02D_TRANSPORT_MATRIX_PASS phase=selftest modes=inprocess,stdio,http-json,http-sse' "$OUT/outer.log"
    (cd "$BUNDLE" && sha256sum -c "$OUT/artifact-manifest.sha256")
else
    ADMITTED=
    for PRIOR in "$PARENT"/isolated-*; do
        [[ -d "$PRIOR" && -f "$PRIOR/outer.exit" && -f "$PRIOR/outer.log" && -f "$PRIOR/artifact-manifest.sha256" ]] || continue
        if [[ $(cat "$PRIOR/outer.exit") = $'CONTAINER_EXIT=0\nTEE_EXIT=0' ]] &&
           cmp -s "$PRIOR/artifact-manifest.sha256" "$OUT/artifact-manifest.sha256" &&
           grep -Fxq 'FS02D_TRANSPORT_MATRIX_PASS phase=selftest modes=inprocess,stdio,http-json,http-sse' "$PRIOR/outer.log"; then
            ADMITTED=$PRIOR
        fi
    done
    [[ -n $ADMITTED ]] || { echo 'HOLD: isolated matrix for exact artifacts missing' >&2; exit 2; }
    printf '%s\n' "$ADMITTED" > "$OUT/isolated-admission.txt"
    if [[ $MODE = faults ]]; then
        # Exact same relocated artifact, private loopback, real Linux socket
        # channel; never a kernel mount or an arbitrary external endpoint.
        set +e
        docker run --rm --pull=never --network none --cpus=2 --memory=4g --memory-swap=4g \
            --cap-drop=ALL --security-opt=no-new-privileges --pids-limit=1024 \
            --user "$(id -u):$(id -g)" -e HOME=/tmp \
            --mount "type=bind,source=$BUNDLE,target=/artifact,readonly" \
            --mount "type=bind,source=$OUT,target=/evidence" \
            --entrypoint /usr/bin/python3 "$IMAGE" -B /artifact/lifecycle_matrix.py \
            --bundle /artifact --output /evidence/matrix 2>&1 | tee "$OUT/outer.log"
        STATUS=("${PIPESTATUS[@]}")
        set -e
        printf 'CONTAINER_EXIT=%s\nTEE_EXIT=%s\n' "${STATUS[0]}" "${STATUS[1]}" | tee "$OUT/outer.exit"
        [[ ${STATUS[0]} = 0 && ${STATUS[1]} = 0 ]]
        grep -Fx 'FS02D5_FAULT_MATRIX_PASS modes=inprocess,stdio,http-json,http-sse cases=12 channel=testSocket' "$OUT/outer.log"
        (cd "$BUNDLE" && sha256sum -c "$OUT/artifact-manifest.sha256")
        exit 0
    fi
    FAULT_ADMITTED=
    for PRIOR in "$PARENT"/faults-*; do
        [[ -d "$PRIOR" && -f "$PRIOR/outer.exit" && -f "$PRIOR/outer.log" && -f "$PRIOR/artifact-manifest.sha256" && -f "$PRIOR/isolated-admission.txt" ]] || continue
        if [[ $(cat "$PRIOR/outer.exit") = $'CONTAINER_EXIT=0\nTEE_EXIT=0' ]] &&
           cmp -s "$PRIOR/artifact-manifest.sha256" "$OUT/artifact-manifest.sha256" &&
           grep -Fxq 'FS02D5_FAULT_MATRIX_PASS modes=inprocess,stdio,http-json,http-sse cases=12 channel=testSocket' "$PRIOR/outer.log"; then
            FAULT_ADMITTED=$PRIOR
        fi
    done
    [[ -n $FAULT_ADMITTED ]] || { echo 'HOLD: fault matrix for exact artifacts missing' >&2; exit 2; }
    printf '%s\n' "$FAULT_ADMITTED" > "$OUT/fault-admission.txt"
    uname -a | tee "$OUT/kernel.txt"
    set +e
    python3 -B "$BUNDLE/transport_matrix.py" --bundle "$BUNDLE" \
        --output "$OUT/matrix" --phase mount --host-window-confirmed 2>&1 | tee "$OUT/outer.log"
    STATUS=("${PIPESTATUS[@]}")
    set -e
    printf 'MATRIX_EXIT=%s\nTEE_EXIT=%s\n' "${STATUS[0]}" "${STATUS[1]}" | tee "$OUT/outer.exit"
    [[ ${STATUS[0]} = 0 && ${STATUS[1]} = 0 ]]
    grep -Fx 'FS02D_TRANSPORT_MATRIX_PASS phase=mount modes=inprocess,stdio,http-json,http-sse' "$OUT/outer.log"
fi
