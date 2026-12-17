# MCPFS · W1 readiness record (draft for T−48 h)

**16 December 2026 · working draft · status `HOLD` · recommendation `NO-GO` for an MCPFS release claim at the next RC cut.** No RC cut date is set. This record is the return point named in [WAVE1-HANDOFF.md](WAVE1-HANDOFF.md) §5 and is updated in place until the checkpoint. MCPFS does not change SDK RC1 admission.

## 1. Identities

| Item | Identity |
| --- | --- |
| R2 qualified input (restored) | `5408cb670707e110ccd2618c3cc6622435f9d3c4`, tree `c9f256e72305b01fcdc48268c1860594b8abc274` |
| GitHub R2 / handoff | `abe160cc3db63cffff6df0f01e1a9d745810249b` / `29d79234775e256efe57b98a5e249d2c534bb058` |
| Shared SDK base | `073af7f74f5876c5704d72ac8e3f044e3ac13258`, still the tip of `work/rc1-first-integrated-sdk` on 16 Dec 23:20 UTC. D3 repair candidate `f299add6`, D4 `71c42a63` (Release RED) and D5 `64500fbb` (diagnostic) are now on GitHub; none is an accepted successor. Repository-wide T−48 ledger: [#98](https://github.com/ThorFuchs/Swift-MCP-SDK/issues/98), `6553bfcc` `Docs/Release/Handoff/2026-12-16/T48-GATE-LEDGER.md`. |
| W1 R3 additions (this record's commit) | `RCWatchMalformedWireTests.swift` SHA-256 `8b6d44a46bbf8b88a577e8f4704f89343576671769f5f461ebb5b75015fcd667`, WAVE1.md W05 row, this file. No production, SDK, manifest, lock or launcher change. |

## 2. Evidence added in this session (cloud container, not the admitted guest)

Environment: Ubuntu 24.04.5 x86_64, 4 vCPU, 15 GiB, no IPv6, root with a separate unprivileged user for the broker. Swift 6.4.2-RELEASE from download.swift.org, signature verified. Python 3.13, GCC 13.3, Git 2.43. **x86_64 is not an admitted MCPFS platform; nothing below is native ARM64 or physical FUSE evidence.**

| Check | Result | Scope |
| --- | --- | --- |
| `restore.py` source check | `W1_R2_SOURCE_VERIFIED` 1,014 blobs, 27 pins; referee 8 accepted / 22+2 rejected | PASS_SCOPED, reproduced |
| `local-broker.sh` (unprivileged) | `BROKER_C_CONTROLS_PASS cases=12`, `HELPER_SIGNAL_MATRIX_PASS cases=4` | PASS_SCOPED, synthetic helper |
| `cache_witness.py selftest`, `test_audit.py` | pass, 3/3 | synthetic |
| Portable `MCPFilesystem`, `RCWatchLifetimeTests` Debug+Release | 12/12 each, exit 0 | RUNTIME_PASS x86_64, Swift 6.4.2 |
| Portable `MCPFilesystem` full Debug+Release | 67 Swift Testing tests, exit 0 | RUNTIME_PASS x86_64 |
| `MCPFilesystemRuntime` on clean R2, consumer lock seeded from root lock exactly as `native.py` | Debug and Release: 19 tests in 3 suites pass, W02 skipped (policy), exit 0 | RUNTIME_PASS x86_64, integrated on `073af7f` |
| Same plus `RCWatchMalformedWireTests` | Debug and Release: 20 tests in 4 suites pass; malformed-wire 5/5 cases | RUNTIME_PASS x86_64 |
| Mutation control (peer sends a valid completion after ACK) | Test fails as required: graceful attribution detected | negative control |

**Full R3 run, 16–17 Dec (same container, candidate `011cd1c`, every consumer lock seeded from the root lock with `--disable-automatic-resolution`, W02 enabled after approval):**

| Check | Debug | Release |
| --- | --- | --- |
| R3 `prepare.py verify`, `native.py selftest`, watch selftests | PASS | — |
| Broker C controls 12/12, PTY signal matrix 4/4 on R3 (unprivileged) | PASS | — |
| `MCPFilesystem`, `MCPFilesystemHost`, `MCPFilesystemLinux`, `MCPFilesystemMountBroker`, `MCPFilesystemSDK` full suites | PASS | PASS |
| `MCPFilesystemRuntime` full suite incl. malformed-wire 5/5 and **W02 quiet test** | PASS (W02 53.6 s) | PASS (W02 32.9 s) |
| Root SDK full suite with `MCP_STDIO_FIXTURE`/`MCP_EXAMPLE_STDIO` (about 870 tests, 8 P03-D seams included) | 2 RED: `nativeHTTPH4KeepaliveWritePressureWitness` (known SDK RED in debug on `073af7f`), `dualLoopbackListenersSharePortAndJoinIndependently` (no IPv6 in container) | 1 RED: the IPv6 test only |

W02 here is `PASS_SCOPED` for TCP/SSE on x86_64 only; ARM64 and physical W02 remain operator. No MCPFS-caused RED was observed. Archive `MCPFS-RC-W1-R3-full-x86_64.tar.gz`, 129,742 bytes, SHA-256 `7dfcc0349ec09152dfd846a1e7f3b72f2b64937c9c5ab439403626b04ad4bc0e`.

Archives in project custody: `MCPFS-RC-W1-R3-local-x86_64.tar.gz` 17,698 bytes SHA-256 `984f9e0b4a07c003824fb7cbeae5738cc7e40a4d11064d850e0442e35c5ae32d` (first runs, unpinned graph, retained) and `MCPFS-RC-W1-R3-local-x86_64-rootlock.tar.gz` 17,006 bytes SHA-256 `4a7b131bd4ef193e43ea582bf75b9daabf1856bf12060bba925a41813fc2167d` (root-lock runs). Seeded consumer lock SHA-256 `2f0f5cf4e7071a1ca4029c0b96df64edb84dac852e2dcb6f9fbf69baef7f020b`.

## 3. Recommendations of the previous MCPFS owner and maintainer decision

Recorded from the frozen W1 R2 session. **Maintainer decision, 16 Dec 23:23 UTC:** Thorsten approved all four recommendations (missing-ACK, W02, W09, consumer lock); asked explicitly whether this includes the 30 s W02 quiet test, he confirmed at 23:52 UTC: “Ja, ist freigegeben.” The concrete establishment bound remains the SDK owner's choice.

| Question | Recommendation | Status |
| --- | --- | --- |
| Missing ACK | Binding establishment deadline owned by the shared SDK. No positive cache before exact ACK; on expiry retire the generation, cancel and join the monitor; a late ACK never reactivates; no reconnect or replay. Bound chosen by the SDK owner; the 10 s HTTP parameter is not that contract. A controlled missing-ACK expiry test does not exist yet (`missingTerminal` covers EOF after ACK). | APPROVED in principle; bound owned by SDK owner, not yet set. Missing-ACK test stays BLOCKED until the bound exists. |
| W02 | Approve the existing 30 s `quietThirtySecondsThenCausalUpdateAndExplicitCompletion` test, then run with `MCPFS_W1_QUIET_APPROVED=1` / `--quiet-policy-confirmed`. Historical 3/4 HOLD unchanged. | APPROVED. Local TCP/SSE run recorded in §2; ARM64 and physical W02 remain operator. |
| W09 | Restricted v1 contract: no inactivity expiry from missing updates; detected loss, explicit completion or authority loss retires the generation; no reconnect; no bounded detection claim for fully silent peers. A guarantee would need an SDK heartbeat or lease contract with its own tests. W02, W05 and the R3 malformed-wire test do not substitute. | APPROVED as the v1 contract. A test of the restricted contract (no false bounded-detection claim) is still to be written. |
| Consumer lock | Keep seeding from the root lock (blob `6493e53772128b4e70ef0c68c55184cd497bde45`, 27 pins); the missing runtime lock was intentional. Add one shared, versioned seeding script for development, CI and qualification with `--disable-automatic-resolution` and a graph check. A second maintained lock only for a separately distributed runtime. | APPROVED. `Tools/seed-consumer-lock.py` (seed, flags, check) added. |
| Plan B for a late SDK successor | Continue W1 (ARM64, FUSE) and P04/P05 preparation; a separately approved minimal backport by the SDK owner with full requalification is possible. No HTTP repair in the MCPFS branch. | Noted |
| PRs #60–#96 | #96 (`80729818`) is the only accepted base. 21 of 22 open MCPFS drafts are superseded as integration items (#70 stays a separate SDK candidate `0fb31f0b`, overlap resolved in Wave 2). Do not re-merge; closure and deletion are a later batch decision. | Noted |
| RC1 | MCPFS `EXPERIMENTAL`, `RELEASE_NOT_ADMITTED`, not an RC1 prerequisite, campaign `POST_RC1_HOLD`, Wave 2 `BLOCKED_ON_QUALIFIED_SHARED_SDK_SUCCESSOR`, release recommendation `NO-GO`. | As recorded in #86, #97 and the T−48 ledger |

Wave 2 needs from the SDK successor: event-driven writer completion vs shutdown with bounded hard abort, an actual H4 keepalive write witness under load, revocation ending only the owned subscription, the D4 TLS lifecycle fix, and distinct normal, forced and transport-failure terminals. Key regressions: `nativeHTTPH4KeepaliveWritePressureWitness`, `revocationEndsOnlyTheOwnedSubscription`, `tlsLifecycleWhileAnotherHTTPSSubscriptionIsOpen`.

Operator planning for the ARM64 window (Mac Studio, Multipass guest `swift-ci-linux`, Ubuntu 24.04.5 aarch64, 2 CPU / 8 GiB, ≥16 GiB free disk, no concurrent heavy SDK build): about 60–90 min in total (native 30–45, review 10–15, physical 15–20). These are estimates; W1 has not been timed on ARM64.

## 4. Findings

1. **Consumer graph drift without a seeded lock.** `Experimental/MCPFilesystemRuntime` has no committed `Package.resolved`. A plain `swift build` resolves 18 of 27 pins to revisions other than the root lock (including swift-nio, swift-nio-ssl, async-http-client, Swift-JSON). The sealed launcher seeds the root lock and uses `--disable-automatic-resolution`, so admitted runs are unaffected, but any ad-hoc or developer run is not on the qualified graph. The first local runs here were on the drifted graph; they are retained and superseded by the root-lock runs. Recommendation: maintainer decides whether consumer packages commit a lock equal to the root lock or document seeding as mandatory.
2. **W05 malformed-wire control now exists (scoped).** A raw owned loopback HTTP/1.1 peer drives the real `HTTPClientTransport`, `Client` validator and `SDKFilesystemBackend`. Invalid JSON event and EOF inside an event surface `JSONFailure(.syntax)`; non-object event `invalidResponse("message is not an object")`; EOF after ACK `noResponse`; `text/plain` listen `contentType("text/plain")`. All retire the watch, grant no cache lifetime and never start a second listen. Not the SDK server, TLS, FUSE or silent-peer.
3. **No production defect demonstrated.** Review of `ResourceWatch`, `SDKFilesystemBackend.monitorResourceChanges` and `ResourceWatchBindings` against W01, W03–W08 found the claim/ACK/live/ended state machine fail-closed on every listed path. W08 authorization revocation still needs the P04 fixture.

## 5. Open gates at this checkpoint

| Gate | Class | State |
| --- | --- | --- |
| Integrated Swift 6.4.2 ARM64 Debug/Release on R3 `011cd1c` (70 case executions + 23 CLI checks, 72 with W02) | OPERATOR_REQUIRED | R3 packet `2d31118` independently reviewed (#97), findings F1–F4 fixed and re-reviewed: operator-ready. W02 approved, so the native run may use `--quiet-policy-confirmed`. NOT_RUN. |
| Seven default physical watch cases on the approved guest | OPERATOR_REQUIRED | NOT_RUN |
| Missing-ACK bound value | SDK owner | Policy approved; numeric bound not set. |
| W09 restricted-contract test | CODEX_READY | Follow-up of the 16 Dec decision. |
| Accepted SDK successor (#22/#83: D5 TLS owner repair, H4, revocation), reconcile 8 seams + #70 | BLOCKED | No successor. Wave 2 not started. |
| Prior 15 physical scenarios on one integrated identity | BLOCKED on successor | NOT_RUN |
| P04 security negatives, P05 install/upgrade/rollback rehearsal, signing, SBOM | PREPARED / MAINTAINER_DECISION | Not started beyond plans in WAVE1.md |
| Independent review of W1 R2/R3 | REVIEW_REQUIRED | Open |

## 6. Recommendation

**NO-GO for any MCPFS release or support claim in the upcoming RC; keep HOLD.** Even with an immediate operator window, the earliest new evidence is native ARM64 W1 on `073af7f`, which cannot transfer to the eventual SDK successor. Wave 2 (successor reconciliation and full physical requalification) cannot start before the SDK owner lands an accepted successor. This matches #86, which classifies MCPFS post-RC1. The SDK RC1 decision is independent of MCPFS.

Next actions, in order: (1) maintainer: decide the three liveness policies and the consumer-lock question; (2) operator: schedule the ARM64 native window after an R3 manifest is reviewed; (3) SDK owner: publish the accepted successor; (4) MCPFS: reconcile seams and requalify on that identity.
