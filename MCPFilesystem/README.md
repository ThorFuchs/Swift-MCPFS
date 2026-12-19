# Swift MCPFS — FS01-A: isolated virtual filesystem core

> Historical FS01-A checkpoint. For the successor's bounded discovery, verified skill projection, SDK adapter and new scoped test results, see [FS01-B](../MCPFilesystemSDK/README.md).

**Status:** SOURCE_CANDIDATE / LOCAL_CORE_DEBUG_RELEASE_PASS / SDK_ADAPTER_NOT_RUN / REVIEW_REQUIRED.
Maintainer opened a separate MCPFS development lane on 2026-12-11. The RC1 release lane remains independent. This experimental package is not an RC1 product, does not amend the RC1 roadmap, and does not authorize integration into main or publication.

## Exact baseline and design authority

- SDK fork: `03824813d6fac67ce99533dc4f66b7c4def1795f`, tree `f673d113fff3e988c7a81800034e3643cb7391b0` (PR #58).
- OpenAI reference: [mcpfs initial public source](https://github.com/openai/mcpfs/tree/48b359f59fb58b7d679594d42dadaa205fd2e62c), Apache-2.0. Use its architecture as a compatibility reference; no Rust source copied, no claim of namespace or ioctl compatibility.
- One SDK protocol/JSON engine. The experimental core is transport-neutral; a later SDK-owned backend will use existing MCPClient and MCPSkillsClient public seams. No alternative MCP protocol engine.
- Independent SwiftPM root, no dependencies; tools 6.2 here solely to enable isolated local compilation. Root SDK tools 6.4 and macOS 15/iOS 18 product contracts unchanged. No root manifest, lock, frozen authority, source or workflow changes.

## FS01-A contract

A host supplies a frozen catalog of named backends. Resource and tool identities are exact UTF-8 bytes; duplicate identities of the same kind within a mount are rejected. ASCII generated aliases are bounded and non-traversing, even for hostile resource URIs or Unicode-equivalent names. Aliases are deterministic for the same catalog but are not stable identifiers across changed snapshots. List/lookup never access the backend. Opening resources lazily fetches bytes and owns an immutable snapshot until release. Opening a tool returns metadata only. Only explicit invoke dispatches a tool, under a host-owned exact-byte allowlist (default deny); no implicit dispatch or automatic retry. Backend owns protocol validation, authorization, transport, resource identity and error handling. Tool error status stays distinct from a thrown transport/protocol error. Closing the VFS invalidates handles and rejects new operations; suspended backend work is not forcibly joined or rolled back.

Logical budgets cover catalog entry count/bytes, simultaneous handles (including pending opens), maximum bytes per open, retained snapshots, concurrent calls, and per-call input/output sizes. The full file-byte reservation is acquired before a suspended read, then converted to actual retained bytes. These are not process RSS or transport payload bounds. Oversized backend returns can already have been allocated before rejection; the real adapter must enforce transport-level limits and avoid unbounded catalog accumulation. Host trust, principal/session binding, explicit resource visibility and safe backend shutdown remain adapter responsibilities. Do not mount this prototype for untrusted OS clients.

## Actual local checks

Local environment: Debian 13 x86_64, Swift 6.2.1 (swift-6.2.1-RELEASE), Swift language mode 6. The standalone package has no external dependencies. Commands from this directory:

    swift test --jobs 2
    swift test -c release --jobs 2

Both completed exit 0 on the final source, six Swift Testing functions each:
- catalogAndExactIdentity
- snapshotsAndHandles
- toolsRequireExplicitPermissionAndInvocation
- limitsAndInflightShutdown
- cancellationRetiresReservation
- exactToolAllowlistAndByteLimits

Exact tested Git blobs (all checked at authoring):
- Package.swift: a9ff0b800b190cd76e0797d86f40a6bca1b3e518
- Sources/MCPFilesystem/VirtualFilesystem.swift: 4fd3b49732d22f044318b4119da14f974257e861
- Tests/MCPFilesystemTests/VirtualFilesystemTests.swift: 9a2a7d905f6f1afbe349628ab0242bd0b2e3d3a9

Raw logs retained as local evidence; no claim of native SDK execution. Earlier four-test debug run preceded the reservation arithmetic hardening and additional cases.

| Log | Bytes | SHA-256 |
|---|---:|---|
| debug.log (earlier candidate) | 2362 | b91347ea327a9c791e1e03599b279fde0690010834b39d195ca3e5270b44df50 |
| debug-r2.log (final candidate) | 2209 | b10f16d66a02499c758fd36c7a64a7a83dda0cdda23e61be62eb39402b1097cf |
| release.log (final candidate) | 2088 | 3b626b51b0b9a60ff9799850b242bdc3a34e55d4fd12e075fe7cf0160ad41116 |

Six tests per configuration are scoped core witnesses using a test backend, not protocol/transport interoperability. No Swift 6.4.2, macOS/iOS, Ubuntu, FUSE, FSKit or actual mount/VM execution. Catalog/cache and concurrency pressure, mutable backing data, backend errors, and complete security/API review are future evidence.

## Independent roadmap

| ID | Scope | Exit |
|---|---|---|
| FS00 | OpenAI MCPFS interoperability with our existing servers | Exact upstream source, real STDIO/HTTP/Skills fixtures, reference observations; separate native host approval |
| FS01-A | Portable frozen VFS with explicit tool dispatch | Current source and isolated scoped tests; independent review |
| FS01-B | Actual SDK adapter | Existing Client discovery/list/read/call and SkillsClient; bounded pagination, exact identity/response validation, error/cancellation mapping; real InProcess fixture and Swift 6.4.2 build |
| FS01-C | Namespace and cache compatibility | Compare upstream path, search, metadata, scripts and skill projection; scoped caching/invalidation, lifecycle and pressure tests |
| FS02 | Linux native mount | Explicit FUSE feasibility, permissions and reference ioctl contract; no tool call on read, owned shutdown, native fixtures |
| FS03 | Apple native projection | FSKit capability/entitlement/network/operation feasibility; no system-wide iOS mount claim |
| FS04 | Agent and VM integration | Explicit transport and authorization ownership; multi-server, CLI and guest isolation; public API and release admission separately decided |

Next dependency-ready task: FS01-B, while FS00 reference qualification may proceed independently on authorized hosts. Keep all source changes isolated from the RC1 sibling; reconcile the final SDK base and API/graph only at an explicit integration milestone.
