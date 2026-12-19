#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
bin=${1:?usage: bash Tools/check-doctor.sh PATH_TO_SWIFT_MCPFS}
tmp=$(mktemp -d /tmp/mcpfs-doctor-XXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
mkdir -m 700 "$tmp/secret-canary" "$tmp/nonempty"
mkdir -m 755 "$tmp/public"
touch "$tmp/nonempty/entry"
ln -s "$tmp/secret-canary" "$tmp/link"
unset P01B_DO_NOT_READ
"$bin" doctor https://example.test "$tmp/secret-canary" --bearer-token-env P01B_DO_NOT_READ > "$tmp/ok"
grep -Fxq 'MOUNTPOINT_PREFLIGHT_VALID: private empty directory; runtime admission NOT_RUN' "$tmp/ok"
reject() {
    local expected=$1 target=$2 rc=0
    "$bin" doctor https://example.test "$target" > "$tmp/reject" 2>&1 || rc=$?
    test "$rc" = 65
    grep -Fxq "MOUNTPOINT_REJECTED: $expected" "$tmp/reject"
    ! grep -Fq "$tmp" "$tmp/reject"
}
reject inaccessible "$tmp/link"
reject inaccessible "$tmp/missing"
reject notPrivate "$tmp/public"
reject notEmpty "$tmp/nonempty"
"$bin" check https://example.test "$tmp/missing" > "$tmp/check"
grep -Fxq 'CONFIGURATION_VALID: 1 server(s); runtime admission NOT_RUN' "$tmp/check"
! grep -Fq "$tmp" "$tmp/ok"
printf 'P01B1_DOCTOR_PASS: 6 cases; OS preflight only, runtime NOT_RUN\n'
