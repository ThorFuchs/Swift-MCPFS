# MCPFS · Codex handoff through T−48 h

**16 December 2026 · MCPFS-RC-W1-R2 · Product completion**

Repository [ThorFuchs/Swift-MCP-SDK](https://github.com/ThorFuchs/Swift-MCP-SDK) · working branch `work/mcpfs-rc-w1-product-closure` · parent issue [#86](https://github.com/ThorFuchs/Swift-MCP-SDK/issues/86)

**Start with the R2 source check below.** The next new evidence is an integrated Swift 6.4.2 Debug and Release run on the admitted ARM64 guest. The current result is `PASS_SCOPED` for local checks, `PREPARED_NOT_RUN` for native Swift and physical FUSE, and `HOLD` for release. No production defect has been demonstrated by this slice.

The dedicated session owns the MCPFS consumer work until the readiness review approximately 48 hours before the intended RC cut. No calendar date has been set here. If the cut is unscheduled, use the checklist at the end as the return point. Keep the parallel SDK owner informed through the existing records. No shared HTTP work, publication or merge is delegated by this document.

## 1. Start in the right checkout

Read [AGENTS.md](../../AGENTS.md), [Agents-App.md](../../Agents-App.md), the [roadmap](../../Docs/Release/RC1-BACKWARD-ROADMAP.md) and [sprint plan](../../Docs/Release/RC1-SPRINT-PLAN.md). Recheck [the campaign ledger](https://github.com/ThorFuchs/Swift-MCP-SDK/issues/86#issuecomment-7701151110), [#96](https://github.com/ThorFuchs/Swift-MCP-SDK/pull/96), [#22](https://github.com/ThorFuchs/Swift-MCP-SDK/pull/22) and [#83](https://github.com/ThorFuchs/Swift-MCP-SDK/issues/83) for newer decisions. Use [WAVE1.md](WAVE1.md) for the detailed test matrix and P04/P05 operating plan.

From a clean checkout of this working branch, run the following in Bash with Python 3.12+ and Git. The checkout needs the R2 commit and its two predecessors. A normal full clone includes them. In a shallow checkout fetch the pinned history with `git fetch --no-tags --depth=3 origin abe160cc3db63cffff6df0f01e1a9d745810249b` if needed.

```bash
set -euo pipefail
git status --short --branch
git log -4 --format='%H %T %s'
Q=Experimental/MCPFilesystemRuntime/Tools/qualification/wave1
WORK=$(mktemp -d)
python3 -B "$Q/restore.py" --output "$WORK/check"
CANDIDATE="$WORK/check/Swift-MCP-SDK"
git -C "$CANDIDATE" status --short --branch
```

On unprivileged Linux with a C compiler and coreutils, also run `bash "$WORK/check/source-check/local-broker.sh" "$CANDIDATE"`. Alternatively, add `--broker` to the initial restore. Use a fresh output directory for each attempt. The source check uses ordinary files, synthetic records and local Git objects. No Docker, network fetch, privileged operation or mount is needed.

The output checkout has no push destination. Keep it clean as the qualification input. Develop on the working branch in the original clone. When a demonstrated defect needs a fix, preserve the failing source and named receipt, make the smallest consumer-owned fix, bind a new candidate and rerun the affected tests. The R2 verifier deliberately rejects a later candidate. Reuse its logic with a separately reviewed manifest.

## 2. Know which identity is being tested

GitHub created new commit headers during transfer. The whole source tree, including every path, blob and mode, is identical for each corresponding pair. The handoff commit above the GitHub R2 commit adds this document and review tools. Keep these identities separate in all results.

| Checkpoint | GitHub commit | Original qualification commit | Tree |
| --- | --- | --- | --- |
| [P03-D](https://github.com/ThorFuchs/Swift-MCP-SDK/issues/86#issuecomment-7679824115) | `80729818fb262567240967d082bb952dbe55d0d5` | Same | `640f31821ef298e8abb255d555e6d8c921055f21` |
| [R1](https://github.com/ThorFuchs/Swift-MCP-SDK/commit/f31a8a63a6aeee32952a6e138078a89205633ead) | `f31a8a63a6aeee32952a6e138078a89205633ead` | `d2942e4c8fb931b8f6c7d4515fc2512399df4867` | `faed25fe134d03dcc6a0b1c85b50f684d4838750` |
| [R2](https://github.com/ThorFuchs/Swift-MCP-SDK/commit/abe160cc3db63cffff6df0f01e1a9d745810249b) | `abe160cc3db63cffff6df0f01e1a9d745810249b` | `5408cb670707e110ccd2618c3cc6622435f9d3c4` | `c9f256e72305b01fcdc48268c1860594b8abc274` |

[restore.py](Tools/qualification/wave1/restore.py) validates both GitHub trees and their parents. Inside a new checkout it reconstructs the original technical-author commits from [the two recorded Git objects](Tools/qualification/wave1/checkpoints.json), checks their object IDs, runs strict Git integrity checks and verifies all 1,014 entries. Never force-push the reconstructed history over the working branch.

- P03-D to R2 adds ten files and 1,760 lines with zero deletions. The [candidate manifest](Tools/qualification/wave1/packet/candidate.json) records every path, Git blob, mode, byte count and SHA-256. No tracked production source, SDK, manifest, frozen reference, CI or dependency changed in W1.
- The root lock blob is `6493e53772128b4e70ef0c68c55184cd497bde45` with 27 pins. The actual dependency checkouts and resolved graph on the new native run remain unverified.
- The [observer export](Tools/qualification/wave1/packet/reference/observer.json) has tree `2bc6554f390c230b59e3f60bb52ce24e0ee67a0b`. Only a disposable export receives the provider and two runtime observers after clean tests. Never ship this build.
- The [R2 result ledger](Tools/qualification/wave1/packet/results.json) records the sealed local snapshot before publication of this working branch. Its local-only disposition and zero remote writes describe that earlier checkpoint.

## 3. Evidence and first work queue

| Area | Actual observation | Next action |
| --- | --- | --- |
| Source and C controls | Git fsck, two patch paths and observer reversal passed. Linux x86_64, GCC 14.2.0, Git 2.56.1, Python 3.12.16. Broker 12/12 and PTY signal matrix 4/4 with synthetic helper. | Reproduce on entry. Retain the physical helper gate. |
| Referee | Eight synthetic traces accepted, 24 corruptions refused, retained descriptor tested on an ordinary file. Console parser checked two archived R1 logs and rejected eight negatives. Event parser accepted one synthetic input and rejected six invalid variants. | Reconcile actual Swift events, console modes, exits and cleanup after the native run. |
| [Previous watch run](https://github.com/ThorFuchs/Swift-MCP-SDK/issues/86#issuecomment-7682252347) | Host cap, server TTL and zero TTL replayed from sealed evidence. The fourth case remained live for 16.158 s. Driver cleanup exited 130. Historical result stays **3/4 HOLD**. | Retain all four old results. Run the new causal witness only after policy approval. |
| Swift | The [R1 slice](https://github.com/ThorFuchs/Swift-MCP-SDK/issues/86#issuecomment-7757336378) used Swift 6.2.1 and parent stand-ins. R2 Swift has no compile, link or runtime result. | `OPERATOR_REQUIRED` for integrated Swift 6.4.2. Expect 12 portable and 18 scripted consumer cases per configuration, 60 total, plus 23 separate CLI checks. |
| Physical watch | No R2 kernel run. | Seven default cases covering host cap, server TTL, zero TTL, pending update, owner stop, catalog and disconnect. W02 adds one physical case and two Swift executions only after approval. |

**CODEX_READY now.** Review [the watch contract](Tools/qualification/wave1/packet/reference/WATCH-CONTRACT-R1.md) and [the driver](Tools/qualification/watch/cache_witness.py). With a suitable local Swift toolchain, exercise the actual dependency-free portable package on the clean snapshot before changing source. Preserve the toolchain, exit and log for each run. The portable manifest requires Swift 6.2 or newer. Report its actual version separately from the integrated 6.4.2 evidence.

```bash
swift --version | tee "$WORK/swift-version.log"
for config in debug release
do
  set +e
  swift test --package-path "$CANDIDATE/Experimental/MCPFilesystem" \
    --scratch-path "$WORK/portable-$config" --jobs 2 -c "$config" \
    --no-parallel --filter RCWatchLifetimeTests 2>&1 | tee "$WORK/portable-$config.log"
  codes=("${PIPESTATUS[@]}")
  set -e
  printf '%s\n' "${codes[0]}" > "$WORK/portable-$config.exit"
  test "${codes[0]}" = 0 && test "${codes[1]}" = 0 || exit 1
done
git -C "$CANDIDATE" status --porcelain
```

Keep the following independent work moving while operator or policy prerequisites are pending.

1. **W01, W03–W08.** Review exact ACK admission, duplicate and foreign filters, pre-ACK reads, absolute TTL, pending invalidation, old snapshots and termination. Distinguish explicit close, peer loss and owner cancellation. Add a separate malformed-wire negative for W05. Scripted invalid notifications cover the client validator only. W08 still needs an admitted authorization and revocation fixture.
2. **W01 timing, W02 and W09.** Obtain the shared SDK decision on establishment, transport progress and silent peers. W02 measures 30 seconds after actual ACK, then a fresh warm hit, targeted update before the earliest expiry, exactly one new provider read and the unchanged original descriptor. W09 and the missing-ACK time bound remain `BLOCKED_POLICY`. Neither the 10 s client parameter nor the default 60 s server lifetime establishes a silent-stall guarantee. No deadline inflation or automatic replay.
3. **P04/P05.** Extend the [pinned Rust comparison](Tools/qualification/wave1/packet/reference/rust.json) from source review to measured behavior. Prepare negative tests for owner isolation, TLS and credentials, mountpoint identity, FUSE/IOCTL, hostile catalogs and uncertain invocation. Prepare clean install, upgrade, rollback, removal, diagnostics, notices and dependency review. Keep tools default-deny. STDIO runtime, executable mounts, authenticated remote operation, cross-UID and x86_64 physical support remain unqualified.

## 4. Operator route and custody

The operator-held `MCPFS-RC-W1-R2.zip` is **474,289 bytes**, SHA-256 `0a3af85c142fff136a06d8976e35ec629453cf4722a47b1575f38f20b244cd4c`. It contains 53 manifest entries, the original bundle, patches, four sealed historical inputs, raw logs and the loader baseline. Keep raw archives, absolute guest paths, credentials and diagnostics private. This public repo contains [the launcher sources for review](Tools/qualification/wave1/packet) with the guest stage path omitted. Run the sealed scripts from the extracted kit. The public review directory alone does not contain the historical logs or loader.

On the approved guest, set `W1_ZIP` to the private ZIP path. From the working branch root use a new directory outside the clone with sufficient space. This block only prepares and verifies the kit.

```bash
set -euo pipefail
Q=Experimental/MCPFilesystemRuntime/Tools/qualification/wave1
RUN_ROOT=$(mktemp -d "$HOME/mcpfs-w1-XXXXXX")
python3 -B "$Q/restore.py" --output "$RUN_ROOT/checked" --packet "$W1_ZIP"
PACK="$RUN_ROOT/checked/MCPFS-RC-W1-R2"
CANDIDATE="$RUN_ROOT/checked/Swift-MCP-SDK"
```

**OPERATOR_REQUIRED.** Serialize heavy work with the SDK owner. Confirm the host, available memory, at least 16 GiB initial free disk, graph window, image and source review. The [approved ARM64 fixture](https://github.com/ThorFuchs/Swift-MCP-SDK/issues/86#issuecomment-7700318099) is `sha256:a56214cbbd2fb97d8b76547f5c47976f7de81f398c1905ab760d3b90ce883fc6`. The launcher checks local image identity, compiler and curl hashes and never pulls a replacement.

```bash
mkdir -m 700 "$RUN_ROOT/native"
bash "$PACK/run-native.sh" "$CANDIDATE" "$RUN_ROOT/native" \
  --host-window-confirmed --graph-window-confirmed
```

**REVIEW_REQUIRED.** Preserve the full build directory and return archive. Set `NATIVE_RUN` to the printed run directory. Independently validate the SHA-256 of `evidence/SHA256SUMS` and use that digest as `REVIEWED_SHA`. The tarball has a separate checksum.

```bash
python3 -B "$PACK/physical_w1.py" review --repo "$CANDIDATE" \
  --native-run "$NATIVE_RUN" --native-manifest-sha256 "$REVIEWED_SHA"
```

After separate physical admission, use the same ARM64 owner and kernel, verified private 15-library stage, package-owned helper, private propagation, zero effective capabilities and accessible FUSE device. An altered or missing binding gives HOLD.

```bash
mkdir -m 700 "$RUN_ROOT/physical"
python3 -B "$PACK/physical_w1.py" run --repo "$CANDIDATE" \
  --native-run "$NATIVE_RUN" --native-manifest-sha256 "$REVIEWED_SHA" \
  --run-parent "$RUN_ROOT/physical" --host-window-confirmed \
  --source-review-confirmed --physical-storage-confirmed
```

Leave `--quiet-policy-confirmed` absent by default. W02 requires explicit shared approval for the initial native run and a reviewed TCP/SSE result on that build before the physical option. Preserve each HOLD, named receipt, error, process join, mount-table comparison, original leaf identity and archive hash. Return `MCPFS-RC-W1-R2-NATIVE-Return.tar.gz` and `MCPFS-RC-W1-R2-WATCH-Return.tar.gz` privately. Report sanitized summaries with exact identities.

## 5. Shared SDK boundary and T−48 h return

**Wave 2 waits for the accepted shared SDK successor.** [The latest D5 diagnostic at handoff](https://github.com/ThorFuchs/Swift-MCP-SDK/issues/83#issuecomment-7760501968) is `PREPARED_NOT_RUN`. The SDK owner controls the native HTTP lifecycle repair, H4, revocation/wire terminal completion, MRTR classification and both HTTP targets. Do not copy a preview repair, modify the owner's branch, re-merge the historical PR stack or promote a diagnostic.

- Recheck the accepted successor and merge base against `073af7f74f5876c5704d72ac8e3f044e3ac13258`. Use the [integration preflight](https://github.com/ThorFuchs/Swift-MCP-SDK/issues/86#issuecomment-7696279706) with the actual successor. P03-D contributes 130 experimental paths plus eight SDK seams. Account for the W1 additions and any subsequent work separately.
- Review `MCPClient/{Client,ClientViews}` with [#70](https://github.com/ThorFuchs/Swift-MCP-SDK/pull/70), which overlaps both files. The other six seams are `MCPServer/{CatalogSnapshot,ProviderDispatch}`, `MCPSkills/{SkillCatalog,SkillProtocol}` and `MCPSkillsClient/{SkillsClient,DynamicSkillReader}`. Preserve the consumer contract tests, root lock, CI and reference boundaries.
- On the reconciled identity rediscover test populations. Run Debug and Release for `MCPClientTests`, `MCPServerTests`, `MCPSkillsClientTests`, `MCPSkillsTests`, `MCPClientWireCacheTests`, `MCPInProcessTests`, `MCPHTTPClientTests` and `MCPHTTPTests`. Agree any wider root suite with its owner. Requalify all consumer packages, the prior 15 physical scenarios and admitted watch cases. No PASS transfers across identities.

**At T−48 h, hand the maintainer one decision record.** Report the actual state even if dependencies are still open.

- [ ] Record one immutable candidate commit/tree or the precise blocker, changed paths, SDK owner decision, graph, pins, binary and loader identities.
- [ ] Reconcile per-target and per-case outcomes, attempts, raw evidence custody, independent reviews and every remaining HOLD or NOT_RUN.
- [ ] State the supported platform and exposure matrix, open security exceptions, distribution and rollback evidence, and which claims must be excluded.
- [ ] Give a Go/No-Go recommendation with owners and next actions. Keep an unmet release prerequisite on HOLD.

**MAINTAINER_DECISION** covers public scope, liveness policy, release and promotion. No tag, release, merge, issue closure, workflow dispatch, ref deletion, force-push or donor change is included in this handoff. MCPFS remains separate from the SDK RC1 admission decision.
