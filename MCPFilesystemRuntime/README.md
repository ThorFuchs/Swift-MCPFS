# MCPFilesystemRuntime — current implementation

See [P02-B: mounted commands and combined Q3 qualification](P02-B.md) for the
current experimental source, command syntax, actual local Swift 6.4.2 evidence
and the prepared successor ARM64/physical handoff. Release admission remains
open. The original P01-B2-A record below is preserved as historical evidence.

# P01-B2-A — concrete HTTP runtime and Linux descriptor binding

Refs #86, #88 and SDK follow-up #89. **SOURCE_CANDIDATE / PORTABLE_AND_DESCRIPTOR_CONTROLS_PASS / NATIVE_SDK_NOT_RUN / REVIEW_REQUIRED / RELEASE_NOT_ADMITTED.** Exact predecessor `56066dcd27947a5128887f880507c8ca6c792501` / tree `6a29ee1f40e799d2d9de4d53bbd3ccd6c47e851c`. Independent experimental Linux consumer, not a root SDK product or a replacement for the existing D5 fixture. Root manifest, pins, SDK source, D5, CI and RC1 remain unchanged.

## Concrete source path

`MountPlan` -> `HTTPRuntimeAdmission` -> one dedicated `AsyncHTTPClient.HTTPClient` + existing `HTTPClientTransport` + existing `Client` per admitted server -> `SDKFilesystemBackend.discover` -> existing `VirtualFilesystem` (merged layout and SDK SHA-256) -> existing `LinuxFilesystemView` -> trusted mount-owner handoff -> existing `FuseDescriptorDriver.serveOwned`. `MountGeneration` owns reverse teardown and finalization. No second MCP, JSON, namespace, crypto, FUSE or ioctl engine. Existing SDK and VFS policy receives the exact per-server flags and UTF-8 allowlist. The mount owner is not called until the complete catalog and view exist. A failed view or handoff retires the VFS; a successfully returned descriptor is recorded before cancellation, consumed once, or closed without serving. The real driver checks the device and owns its descriptor through joined shutdown. The host supplies finalization after the driver joins.

The runtime snapshots each explicitly selected bearer credential exactly once before acquiring sessions; uses only HTTPS or literal `127.0.0.1`/`[::1]` HTTP without credentials; rejects ambiguous authority spellings, reused credential references/values, malformed or oversized bearer strings, and mixed STDIO plans before credential lookup (for endpoint/policy failures). This is intentionally stricter than P01-A syntax admission. It is not secret-memory erasure, an endpoint trust policy or TLS/OAuth qualification. Each HTTP owner uses disallowed redirects, no proxy, fixed headers, no authorizer/challenge retry, a 1 MiB message bound and 10-second per-exchange deadline. `RetiringHTTPTransport` forwards request bytes, routing and mirroring unchanged and latches non-cancelled exchange failures. It does not retry, and ordinary request cancellation does not alone retire the session. A latch is not a persistent connection monitor; no claim about internal HTTP wire retries, post-exchange higher-level protocol failures, remote side-effect rollback, or generic exactly-once. Already admitted exchanges may still be in flight until owner shutdown.

`LinuxOwnedDescriptor` adopts an exclusively transferred fd >= 3, sets CLOEXEC, and permits exactly one transfer. It never retries close on a numeric fd. This is custody, not mount identity. Public runtime uses only the actual device channel and refuses privileged/mismatched real/effective identity. The internal testSocket seam is for qualification only. Executable tool plans require an independently admitted immutable helper identity passed as `ToolScriptProjection`; its existing initializer validates syntax, not installation identity. No executable script helper is admitted by this source slice itself.

## Residual P01-B2-B — intentionally not bypassed

- STDIO requires the isolated child environment and deterministic run readiness contract in #89. No global env mutation, shell wrapper, discovery retry or root SDK change in this slice. No STDIO connection is created by the runtime, including mixed plans.
- `LinuxMountHandoff` requires an independently trusted mount owner. This package does **not** implement `fusermount3` launch, SCM_RIGHTS acquisition, path-to-mounted-descriptor identity, mount namespace/ID and option verification, race-safe unmount, signal supervision, or actual physical mount acquisition. An arbitrary caller's handoff is not an admission receipt. A throwing mount owner must clean up any partially acquired mount itself. The existing CLI `mount`/`unmount` remains NOT_ADMITTED; no production executable is installed or claimed. P01-B2-B must implement that broker before operational mounting is admitted.
- Setup/teardown remains cooperative; no hard bounded termination of arbitrary noncooperative callbacks. Native TLS/authentication, credential isolation across real peers, actual device/abnormal kernel events, Linux ARM64/x86_64, security review and reference runtime parity are separate gates.

## Local evidence and native test handoff

The dependency-free host package was reconstructed from the P01-B1 return, with all eleven retained local file blob identities reconciled to the base (historical README not needed for local test). Debian 13 Linux x86_64, Swift 6.2.1: final Debug and Release 39 test functions / 78 cases each (45 predecessor + 33 new cases). Re-execution of the exact compiled Swift Testing binaries under uid 1000: 78 cases each. Existing CLI controls 12; doctor controls 24 including unprivileged repeat. Total **348 final scoped case executions**. New tests include exact credential selection, cleartext/ambiguous endpoint rejection, duplicate credential authority, malformed bearer, suspended monitor cancellation, latched retirement and actual Linux pipe/fd custody including concurrent transfer. No device or network access for these host tests. The native runtime package manifest, sources and tests were frontend parsed with Swift 6.2.1, **not typechecked or built**; no local graph resolution, because the required 6.4 toolchain and external dependency access are unavailable. Native tests are prepared, not run: actual SDK HTTP JSON and SSE through the actual Linux SOCK_SEQPACKET/FUSE driver and SDK resource read, denied tool dispatch, joined ownership; additional helper-before-credential, delegated no-replay and request-cancellation controls.

Native entry requires an operator-confirmed, isolated Swift 6.4.2 Linux host and exact reviewed candidate checkout/tree, with the original 27-pin SDK graph retained. Use a disposable source copy and external scratch; copy the root admitted Package.resolved into this consumer's package directory, use `--force-resolved-versions`, verify the full pin state and actual dependency checkout revisions before admitting evidence, and retain all failures. Do not silently refresh resolution or edit the root lock. From the disposable checkout:

```sh
R=Experimental/MCPFilesystemRuntime
cp Package.resolved "$R/Package.resolved"   # disposable source only
swift test --package-path "$R" --scratch-path "$RUN/scratch" --force-resolved-versions --jobs 2
swift test --package-path "$R" --scratch-path "$RUN/scratch" --force-resolved-versions -c release --jobs 2
```

Require terminal exits, named case results (4 functions, 5 cases/config), exact dependency and source integrity, logs and before/after checkout state. If the copied lock is not admitted for this consumer, HOLD; do not resolve a new graph. Native socket qualification is not a physical FUSE mount. No CI dispatch, merge, tag or release authorization.
