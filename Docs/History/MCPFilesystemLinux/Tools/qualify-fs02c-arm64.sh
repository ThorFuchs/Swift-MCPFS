#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Operator packet only; never installs, deletes caches, or changes runners.
set -euo pipefail
[[ $# == 2 && "$2" == --host-window-confirmed ]] || { echo 'Usage: bash qualify-fs02c-arm64.sh build|mount --host-window-confirmed'; exit 2; }
MODE="$1"
SOURCE="$(cd "$(dirname "$0")/../../.." && pwd -P)"
OUT="$(dirname "$SOURCE")/out"
TOOLS="$SOURCE/Experimental/MCPFilesystemLinux/Tools"
IMAGE='swift@sha256:23d9b28ad97fb1cf1999edc3a0cb265ee915ed42299a9344e7173d5a6d2b05f4'
[[ $(uname -m) == aarch64 && $(id -u) != 0 ]] || { echo 'HOST HOLD: expected non-root ARM64 Linux'; exit 2; }
[[ -f "$SOURCE/SHA256SUMS" ]] || { echo 'SOURCE HOLD: operator packet manifest missing'; exit 2; }
(cd "$SOURCE" && sha256sum -c SHA256SUMS)
active=$(docker ps -q)
if [[ -n $active ]] || pgrep -x Runner.Worker >/dev/null; then
    echo 'HOST HOLD: active CI work'; exit 2
fi
targets=$(findmnt -rn -o TARGET)
if grep '^/tmp/mcpfs-fs02b-' <<<"$targets"; then
    echo 'HOST HOLD: previous mount remains'; exit 2
fi
preflight() {
    local probe helper
    (cd "$OUT" && sha256sum -c BINARY-SHA256SUMS) || return
    probe=$(awk '$2=="mcpfs-fuse-probe" {print $1}' "$OUT/BINARY-SHA256SUMS") || return
    helper=$(awk '$2=="mcpfs-invoke" {print $1}' "$OUT/BINARY-SHA256SUMS") || return
    [[ $probe =~ ^[0-9a-f]{64}$ && $helper =~ ^[0-9a-f]{64}$ ]] || return 2
    python3 -B "$TOOLS/run-fs02b-mount.py" \
        --probe-binary "$OUT/mcpfs-fuse-probe" --probe-sha256 "$probe" \
        --tool-helper "$OUT/mcpfs-invoke" --tool-helper-sha256 "$helper" "$@"
}
case "$MODE" in
build)
    # The operator checks physical Studio storage (>=12 GiB) immediately before
    # admission. Guest free bytes alone cannot prove physical capacity.
    awk '/MemAvailable:/ {if ($2 < 8388608) exit 2}' /proc/meminfo
    df -Pk "$(dirname "$SOURCE")" | awk 'NR==2 {if ($4 < 2097152) exit 2}'
    docker image inspect "$IMAGE" --format '{{.Id}} {{.Os}}/{{.Architecture}}'
    mkdir -m 700 "$OUT"
    set +e
    docker run --rm --pull=never --network none --cpus=2 --memory=6g --memory-swap=6g \
        --cap-drop=ALL --security-opt=no-new-privileges --user "$(id -u):$(id -g)" \
        --tmpfs /work:rw,exec,nosuid,nodev,size=3g,mode=1777 \
        --tmpfs /tmp:rw,exec,nosuid,nodev,size=512m,mode=1777 -e HOME=/work/home \
        -v "$SOURCE:/source:ro" -v "$OUT:/out:rw" --entrypoint /bin/bash "$IMAGE" -c '
            set -euo pipefail
            mkdir -p "$HOME" /work/src
            cp -r /source/Experimental /work/src/
            swift --version
            cd /work/src/Experimental/MCPFilesystem
            echo "=== CORE DEBUG ==="; swift test --jobs 2
            echo "=== CORE RELEASE ==="; swift test -c release --jobs 2
            cd ../MCPFilesystemLinux
            echo "=== LINUX DEBUG ==="; swift test --jobs 2
            echo "=== LINUX RELEASE ==="; swift test -c release --jobs 2
            for product in mcpfs-fuse-probe mcpfs-invoke; do
                swift build -c release --jobs 2 --static-swift-stdlib --product "$product"
                bin=$(swift build -c release --static-swift-stdlib --show-bin-path)
                install -m 700 "$bin/$product" "/out/$product"
            done
            echo "FS02C_ARM64_BUILD_PASS"
        ' 2>&1 | tee "$OUT/arm64-build.log"
    statuses=("${PIPESTATUS[@]}")
    set -e
    printf 'BUILD_EXIT=%s\nTEE_EXIT=%s\n' "${statuses[0]}" "${statuses[1]}" | tee "$OUT/build.exit"
    [[ ${statuses[0]} == 0 && ${statuses[1]} == 0 ]]
    (cd "$OUT" && sha256sum mcpfs-fuse-probe mcpfs-invoke > BINARY-SHA256SUMS)
    for binary in mcpfs-fuse-probe mcpfs-invoke; do
        ldd "$OUT/$binary" > "$OUT/$binary.ldd"
        cat "$OUT/$binary.ldd"
        if grep -F 'not found' "$OUT/$binary.ldd"; then exit 2; fi
    done
    python3 -B "$TOOLS/test-prebuilt-probe.py" 2>&1 | tee "$OUT/python-tests.log"
    "$OUT/mcpfs-invoke" --help | tee "$OUT/helper-help.log"
    preflight 2>&1 | tee "$OUT/native-preflight.log"
    echo 'FS02C_BUILD_ADMISSION_PASS; mount not started'
    ;;
mount)
    [[ $(cat "$OUT/build.exit") == $'BUILD_EXIT=0\nTEE_EXIT=0' ]]
    grep -Fx FS02C_ARM64_BUILD_PASS "$OUT/arm64-build.log"
    grep -Fx FS02B_PREFLIGHT_ONLY "$OUT/native-preflight.log"
    preflight
    mkdir -m 700 "$OUT/native-mount-001"
    set +e
    preflight --execute --host-window-confirmed 2>&1 | tee "$OUT/native-mount-001/mount.log"
    statuses=("${PIPESTATUS[@]}")
    set -e
    printf 'MOUNT_EXIT=%s\nTEE_EXIT=%s\n' "${statuses[0]}" "${statuses[1]}" | tee "$OUT/native-mount-001/exit.txt"
    cat /proc/self/mountinfo > "$OUT/native-mount-001/post-mountinfo.txt"
    if grep ' /tmp/mcpfs-fs02b-' "$OUT/native-mount-001/post-mountinfo.txt"; then echo 'CLEANUP HOLD'; exit 2; fi
    [[ ${statuses[0]} == 0 && ${statuses[1]} == 0 ]]
    grep -Fx FS02C_NATIVE_SCRIPT_PASS "$OUT/native-mount-001/mount.log"
    grep -Fx FS02B_NATIVE_FIXTURE_PASS "$OUT/native-mount-001/mount.log"
    ;;
*) echo 'Unknown mode'; exit 2;;
esac
