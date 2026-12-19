#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
bin=${1:?usage: bash Tools/check-cli.sh PATH_TO_SWIFT_MCPFS}
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
unset P01A_DO_NOT_READ
"$bin" --help > "$tmp/help"
grep -Fq 'runtime' "$tmp/help" || grep -Fq 'no mount or connection' "$tmp/help"
"$bin" check https://example.test/mcp /tmp/mcp --bearer-token-env P01A_DO_NOT_READ > "$tmp/single"
"$bin" check /tmp/mcp --server docs https://example.test/mcp --resources --server local stdio:// --tools --execute-tools --allow-tool run --command /bin/false '$(not-a-shell)' > "$tmp/multi"
grep -Fxq 'CONFIGURATION_VALID: 1 server(s); runtime admission NOT_RUN' "$tmp/single"
grep -Fxq 'CONFIGURATION_VALID: 2 server(s); runtime admission NOT_RUN' "$tmp/multi"
set +e
"$bin" check https://secret-canary:secret-canary@example.test /tmp/mcp > "$tmp/invalid" 2>&1; a=$?
"$bin" mount https://example.test /tmp/mcp > "$tmp/mount" 2>&1; b=$?
"$bin" secret-canary > "$tmp/unknown" 2>&1; c=$?
set -e
test "$a" = 64 && test "$b" = 69 && test "$c" = 64 || exit 1
grep -Fxq 'CONFIGURATION_REJECTED: invalidEndpoint' "$tmp/invalid"
grep -Fxq 'NOT_ADMITTED: runtime command unavailable in P01-B1' "$tmp/mount"
grep -Fxq 'INVALID_COMMAND' "$tmp/unknown"
if grep -Fq 'secret-canary' "$tmp/invalid" "$tmp/unknown"; then exit 1; fi
printf 'P01A_CLI_PASS: 6 cases; configuration only, runtime NOT_RUN\n'
