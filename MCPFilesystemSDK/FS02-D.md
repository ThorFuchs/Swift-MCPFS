# FS02-D1/D2 — public SDK-backed Linux fixture

**CODEX_READY / SOURCE_CANDIDATE / LOCAL_REGRESSION_PASS / SDK_NATIVE_NOT_RUN / OPERATOR_REQUIRED / REVIEW_REQUIRED.**

Independent Experimental-only overlay on canonical RC1 candidate `56485dd5b04d09ac57a7333fbdacea41676a622a`, tree `95bfbc457e9cd1ae351d5682c5fbaf334d18e94e` (#22). All experimental source comes from reviewed FS02-C `68231760ceeeeaaa18b56336821e343b1675683b` (tree `77208191170823054ed9b64293825a7b6f359cc9`, #75), except explicitly changed/added files in this wave. The overlay has one parent, RC1, and is not a merge of old SDK history. No change to root SDK products, public API, dependencies, root lock, CI, frozen schemas or RC1 branch. #70 resource envelope remains separate, #64–66 open; SDK-backed resource cache remains disabled. The RC1 27-pin graph is resolution-only / security HOLD, not release-admitted. This is diagnostic integration, not an approved change to mandatory RC1 scope.

## Implementation

`MCPFilesystemSDK` retains the portable consumer and all eight historical source-authored tests. Linux-only `mcpfs-sdk-probe` uses the real public `Server`, `Client`, `InProcessSession`, `SkillCatalog` and existing `SDKFilesystemBackend`/Linux view. No independent wire engine, transport mock or direct provider shortcut. One dedicated session, explicit allowedTools, frozen catalog, no backend access during discovery. Bounded audit delegates the original OutgoingRequest and receive callback unchanged, counts attempted/completed real exchanges, exact routed names and provider calls. Four tools (echo/text/fail/denied), two ordinary resources, two fixed skills with three files; page size one. `--self-test` exercises the Linux operations and frame invocation without a kernel mount. `--fuse-fd FD --tool-helper ABSOLUTE` serves the real device via the existing descriptor driver; after joined VFS shutdown, explicitly close the SDK session and require post-close `client.discover()` to fail with InProcessSession.Failure.closed. Cleanup on failure preserves the original and a cleanup error if one occurs. Explicit FUSE DESTROY is separately recorded, not required for native unmount. No credential, network endpoint, or arbitrary server connection in this fixture.

Expected pre-close transport counts: discover 1, tools/list 4, resources/list 5, skills/list 2, resources/read 7, tools/call 5 (24 attempted and completed). Ordinary provider reads: hello twice via aliases, binary once. Verified skill fetches: demo root twice (one supporting-file verification), supporting binary once, extra root once. Exact tool provider calls echo 3, text 1, fail 1, denied 0. No automatic replay. Self-test and real native witness require integer 9007199254740993, multi-frame payload, text and error projection, aliases and denial. Mounted witness adds actual executable CLI, xattrs and filesystem syscalls. Python SDK result checks compare validated JSON object semantics and exact integer type/value, not key ordering or arbitrary whitespace; failure envelope is validated for required expected fields. Previous synthetic FS02-B/C runner modes remain available without --sdk-fixture; SDK mode requires both reviewed prebuilt binaries and exact joined receipt.

## Local evidence and open gates

Actual Debian 13 / x86_64 / Swift 6.2.1: unchanged portable Core Debug 31/31, Release 31/31 (42 executions/config including 12 URI cases); unchanged Linux Swift/C Debug 25/25, Release 25/25. Initial interrupted optimized attempts retained separately. Eleven new Python contract tests and eight existing prebuilt controls passed. New Swift source and manifest parsed with Swift frontend only; not type-checked, manifest-evaluated, linked or executed against actual SDK. No Swift 6.4 toolchain or /dev/fuse in this local host. The eight public SDK tests, SDK executable self-test, native SDK mount, graph audit and runner orchestration have NOT_RUN status. No inherited native PASS from earlier synthetic fixture. Native operator evidence and review required.

## Operator protocol (do not run on the active RC1 host)

Use a new Linux checkout of the exact published overlay and a separate, sufficiently provisioned host (Swift 6.4.2 RELEASE, Ubuntu 24.04 recommended, ARM64 for transfer to Studio VM). Use the exact candidate SHA/tree from the PR, not moving branches. Python 3.12+, git, ldd, and Linux pidfd/subreaper support required. Read-only preflight:

```sh
python3 -B Experimental/MCPFilesystemSDK/Tools/qualify-fs02d.py \
  --checkout "$PWD" --head "$EXPECTED_HEAD" --tree "$EXPECTED_TREE" \
  --run-dir "$HOME/mcpfs-fs02d-run-001"
```

Only after separately confirming an exclusive host window, >=16 GiB physical free (not merely free space inside a sparse VM), >=16 GiB free on the run filesystem and >=8 GiB available memory, and explicit diagnostic graph/fetch authorization, add `--execute --host-window-confirmed --physical-storage-confirmed --graph-window-confirmed` to that command. No automatic start from preflight. This is a substantially larger build than the prior dependency-free RAM builds; do not lower existing SDK disk guards. No use of the current busy RC1 Codespace, no automatic package installation/cache deletion. On a container build host, the operator must enforce equivalent physical/memory/CPU limits and account for the container itself. The script does not inspect the Mac host or other VM/container workloads. Native dependencies may need to be fetched from their locked HTTPS origins; isolated home, no credential forwarding, dependency cache disabled, locked versions/no update. Missing access, missing resources, drift or timeout is HOLD, not authority to change pins.

Runner verifies clean exact source and Experimental-only additions, creates a fresh git archive, verifies source blob bytes and root manifest/lock/supervisor, seeds only the independent SDK consumer lock with canonical pins and harness-computed SHA-256 manifest origin per SEC04-B-R4. Resolves locked versions; audits graph plus workspace schema 7 and all 27 checkout revisions/trees before/after. Uses unchanged RC1 qualification_support.py for owned child cleanup and >=4 GiB live disk guard. Captures separate command stdout/stderr/exit/cleanup receipts, requires exactly eight named SDK test functions per Debug/Release, builds two release products with static Swift stdlib, copies resource bundles (including exact frozen wire schema), checks ldd and runs SDK self-test. A seed is not native resolution evidence. The graph contract deliberately refuses missing/added pins/local identities; actual Linux SwiftPM resolution must establish feasibility. The runner is source-prepared, not native-qualified.

After `FS02D_SDK_BUILD_PASS; native mount not run`, retain full logs and transfer the `native-bundle` directory intact to an independently admitted non-root same-architecture Linux mount host. Preserve executable modes and resource bundle directories, compare artifact manifest and receipt digests to the build return. On that host in the bundle directory:

```sh
sha256sum -c ARTIFACT-SHA256SUMS
ldd bin/mcpfs-sdk-probe
ldd bin/mcpfs-invoke
bin/mcpfs-sdk-probe --self-test
PROBE=$(sha256sum bin/mcpfs-sdk-probe | awk '{print $1}')
HELPER=$(sha256sum bin/mcpfs-invoke | awk '{print $1}')
python3 -B run-fs02b-mount.py --sdk-fixture \
  --probe-binary "$PWD/bin/mcpfs-sdk-probe" --probe-sha256 "$PROBE" \
  --tool-helper "$PWD/bin/mcpfs-invoke" --tool-helper-sha256 "$HELPER"
```

Only after PASS and explicit fresh host admission (no concurrent jobs or residual /tmp/mcpfs-fs02b-* mounts), add `--execute --host-window-confirmed` to the last command, capturing stdout/stderr, real exit code and post-unmount `/proc/self/mountinfo`. Expected `FS02D_SDK_OPERATIONS_PASS`, exact `FS02D_SDK_JOIN closed=true discover=1 toolPages=4 resourcePages=5 skillPages=2 resourceReads=7 reads=3 calls=5 echo=3 text=1 fail=1 denied=0`, descriptor join reads=3 calls=5, `FS02D_SDK_MOUNT_PASS`, zero exit and no residual mount. Return raw build/graph/checkouts/tests/self-test/mount/exit evidence and artifact/source manifests. Binary transfer is separate from build, and the relocated self-test is required to detect missing SwiftPM resources. If any failure, preserve logs and do not retry over a residual mount.

Next: actual external STDIO and Streamable HTTP consumers (FS02-D3/D4), joined lifecycle matrix (D5), full reference differential, security/license/distribution review and maintainer admission on final RC1 tree. Experimental companion only if both lanes pass. Apple FSKit remains separate. No merge/tag/release or CI dispatch authorized.
