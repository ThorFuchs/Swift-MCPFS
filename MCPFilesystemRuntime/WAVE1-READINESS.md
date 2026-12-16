# MCPFS · W1 readiness record (draft for T−48 h)

**16 December 2026 · working draft · status `HOLD` · recommendation `NO-GO` for an MCPFS release claim at the next RC cut.** No RC cut date is set. This record is the return point named in [WAVE1-HANDOFF.md](WAVE1-HANDOFF.md) §5 and is updated in place until the checkpoint. MCPFS does not change SDK RC1 admission.

## 1. Identities

| Item | Identity |
| --- | --- |
| R2 qualified input (restored) | `5408cb670707e110ccd2618c3cc6622435f9d3c4`, tree `c9f256e72305b01fcdc48268c1860594b8abc274` |
| GitHub R2 / handoff | `abe160cc3db63cffff6df0f01e1a9d745810249b` / `29d79234775e256efe57b98a5e249d2c534bb058` |
| Shared SDK base | `073af7f74f5876c5704d72ac8e3f044e3ac13258`. No accepted successor on GitHub as of 16 Dec 14:29 UTC (SDK thread). `4cff2fd8` and D5 remain local-only. |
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

Archives in project custody: `MCPFS-RC-W1-R3-local-x86_64.tar.gz` 17,698 bytes SHA-256 `984f9e0b4a07c003824fb7cbeae5738cc7e40a4d11064d850e0442e35c5ae32d` (first runs, unpinned graph, retained) and `MCPFS-RC-W1-R3-local-x86_64-rootlock.tar.gz` 17,006 bytes SHA-256 `4a7b131bd4ef193e43ea582bf75b9daabf1856bf12060bba925a41813fc2167d` (root-lock runs). Seeded consumer lock SHA-256 `2f0f5cf4e7071a1ca4029c0b96df64edb84dac852e2dcb6f9fbf69baef7f020b`.

## 3. Findings

1. **Consumer graph drift without a seeded lock.** `Experimental/MCPFilesystemRuntime` has no committed `Package.resolved`. A plain `swift build` resolves 18 of 27 pins to revisions other than the root lock (including swift-nio, swift-nio-ssl, async-http-client, Swift-JSON). The sealed launcher seeds the root lock and uses `--disable-automatic-resolution`, so admitted runs are unaffected, but any ad-hoc or developer run is not on the qualified graph. The first local runs here were on the drifted graph; they are retained and superseded by the root-lock runs. Recommendation: maintainer decides whether consumer packages commit a lock equal to the root lock or document seeding as mandatory.
2. **W05 malformed-wire control now exists (scoped).** A raw owned loopback HTTP/1.1 peer drives the real `HTTPClientTransport`, `Client` validator and `SDKFilesystemBackend`. Invalid JSON event and EOF inside an event surface `JSONFailure(.syntax)`; non-object event `invalidResponse("message is not an object")`; EOF after ACK `noResponse`; `text/plain` listen `contentType("text/plain")`. All retire the watch, grant no cache lifetime and never start a second listen. Not the SDK server, TLS, FUSE or silent-peer.
3. **No production defect demonstrated.** Review of `ResourceWatch`, `SDKFilesystemBackend.monitorResourceChanges` and `ResourceWatchBindings` against W01, W03–W08 found the claim/ACK/live/ended state machine fail-closed on every listed path. W08 authorization revocation still needs the P04 fixture.

## 4. Open gates at this checkpoint

| Gate | Class | State |
| --- | --- | --- |
| Integrated Swift 6.4.2 ARM64 Debug/Release (60 executions + 23 CLI checks) | OPERATOR_REQUIRED | NOT_RUN. R2 launcher rejects R3 by design; a reviewed R3 manifest is needed to include the new suite. |
| Seven default physical watch cases on the approved guest | OPERATOR_REQUIRED | NOT_RUN |
| Missing-ACK bound, W02 30 s quiet window, W09 silent peer | MAINTAINER_DECISION | BLOCKED_POLICY. SDK owner has no position; maintainer only. |
| Accepted SDK successor (#22/#83: D5 TLS owner repair, H4, revocation), reconcile 8 seams + #70 | BLOCKED | No successor. Wave 2 not started. |
| Prior 15 physical scenarios on one integrated identity | BLOCKED on successor | NOT_RUN |
| P04 security negatives, P05 install/upgrade/rollback rehearsal, signing, SBOM | PREPARED / MAINTAINER_DECISION | Not started beyond plans in WAVE1.md |
| Independent review of W1 R2/R3 | REVIEW_REQUIRED | Open |

## 5. Recommendation

**NO-GO for any MCPFS release or support claim in the upcoming RC; keep HOLD.** Even with an immediate operator window, the earliest new evidence is native ARM64 W1 on `073af7f`, which cannot transfer to the eventual SDK successor. Wave 2 (successor reconciliation and full physical requalification) cannot start before the SDK owner lands an accepted successor. This matches #86, which classifies MCPFS post-RC1. The SDK RC1 decision is independent of MCPFS.

Next actions, in order: (1) maintainer: decide the three liveness policies and the consumer-lock question; (2) operator: schedule the ARM64 native window after an R3 manifest is reviewed; (3) SDK owner: publish the accepted successor; (4) MCPFS: reconcile seams and requalify on that identity.
