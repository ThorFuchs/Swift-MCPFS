# MCPFS Wave 1 · Product completion

Qualification work against P03-D on 16 December 2026. Production, dependency and SDK inputs remain frozen. No ARM64, FUSE, distribution or release admission follows from this change. The companion delivery binds the commit and the export separately. Keep product decisions with the maintainer and liveness semantics with the SDK owner.

## Consumer guarantees to measure

| ID | Control | Required observation and scope |
| --- | --- | --- |
| W01 | `RCWatchLifetimeTests` and `RCWatchConsumerTests` | An exact admitted ACK after one listen can enable caching. Duplicate URI, duplicate ACK, wrong URI, missing catalog flag, missing URI, foreign ID and events before ACK must fail. A delayed ACK must never authorize the result of an already pending read. Missing-ACK time bound stays BLOCKED_POLICY. |
| W02 | `RCWatchQuietHTTPTests` and `quiet-update` | With shared approval only, start the fixed 30 s interval after accepted ACK. No reads in that interval. Immediately establish version 1 twice on separate opens, publish an update, wait for the client invalidation callback, observe version 2 before the earliest possible expiry and read version 1 on the original valid descriptor. |
| W03 | `host-cap-update`, `server-ttl`, `zero-ttl` | Separate the 4 s host cap from 30 s at the server, 2.5 s server TTL from a 6 s host cap, and three independent fetches at zero TTL. Allow 150 ms beyond the latest possible shorter expiry while staying below the longer bound. |
| W04 | Explicit close after each TTL or update case | A returned exchange and watchEnded precede exactly one clean lifecycle receipt. No new listen. Natural completion remains distinct from peer loss. |
| W05 | `disconnect` and scripted notification negatives | Stop the owned loopback fixture abruptly after the warm hit. Retain the actual exchange and monitor error, process status and cleanup. Reject graceful attribution. Invalid URI type, foreign correlation and missing terminal result are separate client-validator tests. `RCWatchMalformedWireTests` adds a raw owned loopback HTTP/1.1 peer against the real `HTTPClientTransport`, `Client` validator and consumer backend: invalid JSON event, EOF inside an event, non-object event, EOF without terminal result and an unadmitted listen media type. Each must preserve its exact error, never report `watchEnded`, grant no cache lifetime and never start a second listen. This is not the SDK server, TLS, FUSE or a silent-peer witness. SDK forced-vs-graceful shutdown still needs independent evidence. |
| W06 | `notificationDetachesInFlightPublication` and `pending-update` | Arm the real provider, observe entry, publish, wait for completed invalidation and release the old request. Require versions 1, 2, 2, 1 with exactly two provider entries. |
| W07 | `shutdownDuringReadCannotReopenAuthority` and `owner-stop` | VFS shutdown during a blocked provider read, client task cancellation and join, denied reuse. Physical SIGTERM with a warm watch must yield cancelled, 130, one retirement, no cleanup failures and exact mount restoration. |
| W08 | `catalog` and scripted catalog change | Invalidate the frozen projection and require terminal retirement. This covers an anonymous catalog event. Revocation and cross-authority remount require P04. |
| W09 | Silent peer | BLOCKED_POLICY. No stall bound or heartbeat inferred. |

`MCPServer.Server.make` defaults to `EventPolicy()`. `EventChannel.swift` sets its default subscription lifetime to 60,000 ms. `SubscriptionHub.swift` starts that finite server lifetime after emitting the ACK and activating filters, then attempts cancellation and a complete result. `ServerConfiguration.swift` sets an ordinary request deadline of 120,000 ms. The consumer passes 10 s to `HTTPClientTransport`. These are distinct from the 30 s maximum cache TTL, a proposed 30 s observation window and the driver’s 16 s post-trigger join check. None establishes a client-side guarantee for an unresponsive peer. A server may also close early. The previous 16.158 s observation remains a 3/4 HOLD.

### Running the local controls

From the repository root, run the two commands below. They use ordinary files and temporary synthetic receipts only.

```sh
python3 -B Experimental/MCPFilesystemRuntime/Tools/qualification/watch/cache_witness.py selftest
python3 -B Experimental/MCPFilesystemRuntime/Tools/qualification/watch/test_audit.py -v
```

Use the companion operator launcher for integrated tests. The default filters exclude W02. The test itself requires `MCPFS_W1_QUIET_APPROVED=1`. A skipped case cannot qualify. The launcher tests the clean candidate before applying `overlay.py` in a disposable export. The observer logs one listen, the accepted client ACK, completed effects and terminal errors in the anonymous test environment. It generates an explicit diff and a distinct tree. Never ship this instrumented runtime or mount private data with it. An unexpected error, late observation or ambiguous race gives HOLD. There is no failed-case retry.

## P04 comparison and exposure

Static source comparison against [openai/mcpfs](https://github.com/openai/mcpfs/tree/48b359f59fb58b7d679594d42dadaa205fd2e62c) at `48b359f59fb58b7d679594d42dadaa205fd2e62c`, tree `7ace8418180bb80176659e8cd7c7913c61be76c0`. Workspace 0.1.0, Apache-2.0. No Rust build, runtime differential or third-party source import. Pin the same original for a later behavioral comparison.

| Surface | Rust reference | Swift boundary at D |
| --- | --- | --- |
| Binary and transport | `mcpfs-fusefs`, virtio-fs backend and guest helper. HTTP and local STDIO. | Portable `swift-mcpfs` and separate Linux `swift-mcpfs-native`. Native foreground HTTP(S) only. STDIO has configuration syntax. Virtio-fs is outside this candidate. |
| Discovery | Single URI and named servers, explicit extra resources | Single endpoint or up to 16 named servers. Explicit resources, tools and skills per server. Frozen catalog. Template grants are bounded to one segment variable in the CLI. |
| Credentials | Single-server ambient token or per-server environment name | Explicit environment name on HTTPS. No input secret in argv. No redirect, proxy or challenge fallback. Authenticated remote operation awaits separate evidence. |
| Reads and cache | Rust `vfs/src/cache.rs` has 30 s TTL, 16 MiB, 256 entries and eight watched resources. Multipart content uses an array. | Default raw singleton. Ordered contents or validated envelope are explicit and uncached. Positive lifetime requires admitted watched URI, accepted ACK, validated server TTL and host cap. At most 64 CLI watch URIs per server. |
| Tools | Mounted shell commands with option or JSON input | Tools default off. Listing and help are metadata. A grant requires tools, execution opt-in and named allowlist together. Foreground runtime has no admitted executable helper. Explicit `invoke` accepts one input form and never replays automatically. |
| Stop | Foreground mount and external unmount helper | Only stop the owning foreground process. Path-based unmount is unavailable. Reconnection or remount requires explicit fresh ownership. |

### P04 negative and platform matrix

`plan_controls.py` sends only `check` to a pristine native build. It checks 5 accepted and 18 rejected configurations with exact exit, stdout and stderr. It uses reserved names, an unused marker and an absent program. It never uses an external service. Static and parser controls have narrower scope than the following native gates.

| Gate | Required operation and refusal evidence | Status |
| --- | --- | --- |
| ARM64 Linux | Ubuntu 24.04 guest, Swift 6.4.2, approved curl image, exact loader, owner-only 0700 parent and leaf, private mount propagation and verified FUSE helper. Replay all 15 prior physical scenarios and new cases on final integrated source. | R2 prepared. Full rerun pending Wave 2. |
| x86_64 Linux | Rediscover loader, compiler, UID, helper and signal evidence on dedicated native infrastructure. Replay the same cases. | Local broker and PTY controls only. |
| Portable and other hosts | Test plan, metadata limits and VFS in isolation. Keep actual mount operations unavailable in portable profile. | No macOS or VM mount claim. |
| Identity and filesystem | Reject non-owner and shared paths, symlinks, occupied leaves and changes of inode. Check read-only, noexec, nodev, nosuid, default_permissions, absence of shared access, worker joins and exact restoration under signals. | Physical and cross-UID evidence pending. |
| Transport and secrets | Reject cleartext credential references, endpoint credentials, unexpected redirect and proxy use. Use an owned HTTPS fixture to exercise missing, invalid, expired and revoked authority. Assert no secret disclosure, no fallback, no reused old bytes and an explicit new session. | Parser controls prepared. Wire and remount evidence pending. |
| Runtime and limits | Check deny by default, oversized catalogs and payloads, hostile names, malformed or incomplete events, concurrent stop, interrupted helper, failed finalization and no replay after an uncertain submission. Retain actual causes and cleanup separately. | Consumer controls prepared. SDK delivery, malformed-wire and native negatives pending. |

## P05 operations draft

1. **Verify before install.** Obtain a reviewed distribution artifact, digest, signing identity, supported architecture, compatible loader inventory, SBOM, notices and matching source. Verify the detached signature and checksums before staging. No installer is authorized here. Exclude fixture, observer, credentials, scratch builds and development libraries. Use the distribution’s FUSE helper under its existing owner and package policy.
2. **Stage and dry-run.** Use a version-specific, immutable location and a clean environment. Keep the last accepted version available. Example syntax checks follow. The endpoint is a reserved example. `doctor` requires a real private parent and leaf for broker preflight. Neither command starts an HTTP session or mounts a filesystem.

```sh
swift-mcpfs-native check https://example.invalid/mcp /absolute/private/mnt --resources --watch-resource resource://demo/text --cache-ms 4000
swift-mcpfs-native doctor https://example.invalid/mcp /absolute/private/mnt --resources
```

3. **Run after admission.** Confirm the exact owner, helper, device and namespace. Use `mount --experimental-native` with an explicitly approved endpoint. Start with read-only resources only. Monitor the foreground owner. Stop via SIGINT or SIGTERM, wait for joins and finalization, and compare the entire table and original directory identity. After uncertain tool submission, reconcile with the remote owner before any new action.
4. **Upgrade and roll back.** Drain all owned sessions first. Verify both releases, stage alongside, validate check and doctor, switch the selected executable atomically, and open a fresh generation for an approved smoke test. Roll back only to a still-admitted artifact with its matching loader. Never reuse authority, cache or open descriptors across generations.
5. **Uninstall.** Prove no live mount, helper or owned worker remains. Remove only files listed in the product installation manifest. Preserve shared dependencies, the system helper, user files and evidence. Revoke dedicated test credentials via their owner. Stop and retain evidence on unexpected paths.
6. **Diagnose.** Record the artifact and source identities, platform, helper and loader hashes, preflight category, sanitized arguments, exit and lifecycle counters. Exit 64 means rejected input, 65 a broker or runtime admission failure, 69 unavailable, 74 a runtime or local command failure, and 130 requires an independently checked cancellation and cleanup receipt. An invocation may return 2 for uncertain dispatch. Keep raw anonymous qualification traces private. Redact tokens, payloads and private paths before sharing diagnostics.

Maintainer choices remain open for target platforms, authenticated and executable profiles, STDIO and guest support, dynamic-skill digest guarantees, packaging format, bundled versus host-owned libraries, update channel, signing and revocation. A signed clean-install, upgrade, failed-upgrade rollback and uninstall rehearsal on each supported platform is required before distribution.
