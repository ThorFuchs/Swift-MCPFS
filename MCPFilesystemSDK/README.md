# Swift MCPFS — FS01-B: SDK consumer adapter

> Current successor: [FS01-D](FS01-D.md), merged namespaces, long-name hashing and handle invocation.

> Historical FS01-B checkpoint. See [FS01-C](FS01-C.md) for the successor's hierarchical layout, shared fixed-skill authority, cache, search and scoped qualification evidence.

**Status:** SOURCE_CANDIDATE / PORTABLE_CORE_DEBUG_RELEASE_PASS / SDK_ADAPTER_NATIVE_NOT_RUN / REVIEW_REQUIRED.

This independent post-RC1 experiment is stacked on FS01-A (#60), exact parent `8d5171928b2a04dce5aaffbadb612cb51feed3f4`. No changes to the RC1 root manifest, root product inventory, root dependency graph, existing SDK source, reference material, or CI. The portable core remains a zero-dependency Swift 6.2 package for isolated local tests. This consumer package uses Swift tools 6.4 and the existing SDK through an explicit local package dependency, matching the established standalone consumer pattern. Swift-JSON 1.11.0 is the same declared minimum as the SDK; no new shipping dependency or lock admission. No resolver was run for this new consumer.

## Implemented contracts

- One host-owned, dedicated MCPClient per mount and effective authorization context. Discover with the existing server/discover and capabilities; expose resources, tools and skills only if explicitly enabled. Tool execution separately requires a host allowlist of exact UTF-8 names intersected with observed tools. All categories default deny. Metadata reads never dispatch tools.
- Global per-mount finite discovery ledger: page count, observed identity count and logical serialized/identity/cursor bytes, across resource/tool/skill listings. Opaque cursor identity is byte exact; empty is valid; repeated cursors, duplicate identities and exceeded budgets fail closed. No incomplete Mount is returned. The SDK's own catalog cache may already have observed pages; the host must discard the dedicated client after a failed discovery, not reuse its partial listing as authority.
- Resource projection lazily accepts exactly one returned content entry matching the requested URI byte for byte. Text is UTF-8, blobs are decoded bytes from the SDK. No silent concatenation or selection from an ambiguous result. Raw skill-scheme resources are excluded from this ordinary path (ASCII case insensitive).
- Fixed skill manifest projection uses SkillsClient.list, load and file. Check exact skill-root containment, reject empty/dot/dot-dot path components, charge serialized manifest bytes and every file identity, check declared file sizes before publication. Overlapping skill manifests, including nested skills, fail closed for this increment; shared-file authority and dynamic directory manifests belong to FS01-C. Read the verified SKILL.md before returning any supporting file. Delegate size, SHA-256, UTF-8/frontmatter and originating Client validation to the existing MCPSkillsClient implementation. No cache or execution of downloaded skills. The VFS has a separate skill read method with default deny; no fallback to raw resource reads.
- Tool metadata and complete tool results preserve the full validated JSON object through MCPProtocol.WireCodec and Swift-JSON; this preserves JSON semantics, not byte-identical transport framing. Parse an explicit object of arguments; no implicit empty input, no Foundation JSONSerialization, no additional parser, no retry. A noncomplete extension result is reported as a distinct post-dispatch error, not success or a rollback. A tool-reported isError remains distinct from a thrown transport/protocol/projection error.
- The host owns session close, access control, and current authorization context. VFS shutdown rejects new operations and retires handles, but cannot forcibly join noncooperative external work. A frozen projection is not a remote catalog snapshot, revocation mechanism, or security proxy. Never independently refresh the tool catalog on a mounted Client. Recreate a mount/client on catalog or authorization changes. Use VFS operations, not its backend directly, for VFS handle and concurrent-call budgets. Logical limits are not RSS limits; SDK-decoded values may already exist before VFS rejection.

Current path aliases remain flat, ASCII and deterministic for a frozen catalog. The skills directory contains verified file projections, not yet the OpenAI hierarchical layout. Resource templates, prompts, subscriptions/cache, search, executable scripts, Linux ioctl compatibility, mount adapters and actual Apple devices remain separate. The host may not expose arbitrary OS clients to this prototype.

## Actual scoped core tests

Exact core source on Debian 13 x86_64, Swift 6.2.1 language mode 6. No SDK or external dependencies built. FS01-A six test functions preserved; four additional functions:
- cursorBytesAndCycles
- admissionIsAtomicAndExact
- cursorChargeSurvivesListingReset
- skillsDoNotFallThroughToResources

Commands from Experimental/MCPFilesystem: `swift test --jobs 2` and `swift test -c release --jobs 2`. Debug exit 0, ten functions PASS. First Release invocation interrupted by the tool execution timeout during compilation; no terminal receipt and no test result. Subsequent optimized run on unchanged sources completed exit 0, ten functions PASS. Retain the interrupted log rather than relabel it.

| Log | Bytes | SHA-256 |
|---|---:|---|
| debug-core.log | 3205 | b93f7bee4d99b6910e76e9b9ecf11155eca1c262f127aa147ef44bba002e9060 |
| release-core.log (interrupted) | 155 | abe09d728c2ba788c89cc42708c0b57a5f9331b699f29e1e1b6f10e9f2f08c76 |
| release-core-r2.log | 2586 | e19f326bbf17d383f963f2d4fb37774d6c65d89ceb3f6f3197e0aaa74bf17b4e |

Tested Git blobs:
- MCPFilesystem/Package.swift a9ff0b800b190cd76e0797d86f40a6bca1b3e518
- MCPFilesystem/Sources/MCPFilesystem/VirtualFilesystem.swift cc9e202630f7a95e8b84e05c48acc0e7e903a275
- MCPFilesystem/Sources/MCPFilesystem/CatalogDiscoveryBudget.swift c2e15c9eadea9149b046c67eff769487e573d0e2
- MCPFilesystem/Tests/MCPFilesystemTests/VirtualFilesystemTests.swift 9a2a7d905f6f1afbe349628ab0242bd0b2e3d3a9
- MCPFilesystem/Tests/MCPFilesystemTests/CatalogDiscoveryBudgetTests.swift ee249d10a7ab6cbaa46423f633d53fa1c3df0a2f

## Public SDK consumer qualification — prepared, not run

Four new native integration functions in InProcessProjectionTests.swift:
- realSDKResourceAndSkillProjection: actual provider catalog and pagination, text and binary bytes, verified skill root/supporting file, no raw skill bypass, lifecycle.
- realSDKExplicitToolExecutionAndExactJSON: metadata without invocation, default deny and invalid arguments, exact integer 9007199254740993 through actual client and server, full result envelope.
- realSDKToolErrorIsNotTransportFailure: remote tool isError preserved.
- realSDKDiscoveryLimitsAndDefaultDeny: zero exposed entries by default and bounded incomplete pagination.

These tests use public production Client, Server, InProcessSession, SkillCatalog and WireCodec; no @testable SDK imports, no test-only transport. They were source-authored against the pinned SDK API and are not compiled or executed here. The underlying SDK at the fork base still has a proposed, unresolved dependency graph (#58); do not qualify or refresh this consumer's graph before the RC1 graph is admitted and an exact new MCPFS candidate is established. Use a fresh isolated worktree on that reviewed candidate and explicitly reserved host window, no overlapping heavy RC1 jobs. Record exact commit/tree, toolchain, actual graph/lock and checkout revisions, before/after source state and test logs/exits. Then run the new standalone consumer's swift test --jobs 2 and swift test -c release --jobs 2 with reviewed exact resolution; preserve all failures and do not infer native admission from the core results. No CI dispatch, merge or publication.

## Developer Experience observations

Existing public SDK seams suffice for source authoring. No new root symbol/product or protocol engine required. Consumer friction: dedicated Client and catalog lifecycle must be coordinated by the host; SkillsClient currently verifies fixed manifests and requires loading the entry before supporting file reads; discovery exposes full pages before adapter accounting; cached public metadata and streaming invalidation are not yet exposed as an atomic consumer snapshot. These are review topics, not verified SDK defects. No root change proposed during the sibling RC1 run.

Next: FS01-C reference semantics and security review, then real SDK consumer qualification on the admitted graph. FS00 upstream interoperability remains independently preparable. Linux and Apple mounts remain future gates.
