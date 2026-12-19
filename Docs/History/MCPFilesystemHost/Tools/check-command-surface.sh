#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
bin=${1:?binary required}; profile=${2:?portable or native}
[[ $profile = portable || $profile = native ]]
tmp=$(mktemp -d); trap 'rm -rf -- "$tmp"' EXIT
for name in check doctor mount unmount invoke search inspect; do
    "$bin" help "$name" > "$tmp/help"
    "$bin" "$name" --help > "$tmp/alternate"
    cmp "$tmp/help" "$tmp/alternate"
    grep -Fq "$name" "$tmp/help"
done
"$bin" check https://example.test/mcp /tmp/missing --bearer-token-env P02_UNSET > "$tmp/check"
grep -Fxq 'CONFIGURATION_VALID: 1 server(s); runtime admission NOT_RUN' "$tmp/check"
reject() { local expected=$1; shift; local rc=0; "$bin" "$@" > "$tmp/reject" 2>&1 || rc=$?; test "$rc" = "$expected"; ! grep -Fq secret-canary "$tmp/reject"; }
reject 69 mount https://example.test /tmp/missing
reject 69 unmount /tmp/secret-canary
if [[ $profile = portable ]]; then
    for name in invoke search inspect; do reject 69 "$name" /tmp/secret-canary; done
else
    reject 64 invoke /tmp/secret-canary
    reject 64 search /tmp/secret-canary
    reject 64 inspect relative-secret-canary
fi
reject 64 check https://user:secret-canary@example.test /tmp/missing
reject 64 help secret-canary
printf 'P02_COMMAND_SURFACE_PASS profile=%s cases=15; no transport/mount\n' "$profile"
