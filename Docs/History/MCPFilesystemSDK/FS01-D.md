# Swift MCPFS — FS01-D: merged views and handle invocation

**Status:** SOURCE_CANDIDATE / PORTABLE_CORE_DEBUG_RELEASE_PASS / SDK_ADAPTER_NATIVE_NOT_RUN / REFERENCE_RUNTIME_NOT_RUN / REVIEW_REQUIRED.

Exact parent: `3b6986f74cf67515fba1af51e44e5c4e605ad88c`, tree `61ad6171333dfa5ac7d0330183575418d759a987` (PR #63). Reference: [OpenAI MCPFS initial release](https://github.com/openai/mcpfs/tree/48b359f59fb58b7d679594d42dadaa205fd2e62c), vfs/src/tree.rs, vfs/src/mcp.rs, ioctl/src/lib.rs. Independent Swift implementation of selected reference semantics. No RC1 root source/manifest/product/pin/CI edits in this packet.

## Source contracts

- FS01-D1: explicit .merged layout, preserving named views, structural directory union, conflicting files and skill roots prefixed with server label, reserved server names mapped under ~server-. A file-directory collision splits both origins. Canonical search in merged views only. Each alias carries original mount/backend/allowlist identity; cache invalidation and reads use original mount, never inferred path prefixes. Every alias and directory is admitted against existing catalog limits. No inode/hard-link or directory-MIME semantics yet.
- FS01-D2: optional host SHA-256 provider, exact percent-encoded name preimages, suffix concatenation, long URI fallback and long conflict alias hashing as in reference. Raw input cap 65,536 bytes with hashing; without hashing, previous rejection limits retained. Additional path/node budgets apply; fixed skill manifest URI cap remains 3000. No new cryptographic implementation. Experimental SDK adapter declares the existing SDK swift-crypto 5.2.0 minimum as a direct dependency with Linux-only Crypto product and uses CryptoKit on Apple. No root dependency change or resolved graph admission. Local tests use independently generated hashlib digest fixtures and check exact preimages, not production SHA execution. Actual crypto provider test prepared, not run. Duplicate projected file paths rejected; no general claim of collision detection for a deliberately incorrect digest provider.
- FS01-D3: SDK adapter retains the full validated ToolOutput envelope; additional ToolProjection chooses error envelope, present structuredContent (including explicit null), a single unannotated text block as JSON string, or content array. Uses WireCodec/Swift-JSON, no extra parser. Both full result and selected bytes individually limited. Extension result types rejected without retry. Helper vectors are synthetic; they do not prove that every shape is valid under the SDK frozen wire schema. Full native SDK tests NOT_RUN.
- FS01-D4: explicit tool-handle APPEND/RUN/NEXT state. 4096-byte frames, 4-byte little-endian length and max 4092 payload. Allowed tool handles have independent state. OPEN/read does not execute. RUN seals before await; concurrent/repeated RUN rejected. All failures after sealing are terminal, including local refusal; this is deliberately stricter than the reference's retry of malformed pre-dispatch JSON. Input bytes and unread output charged against one 16 MiB default logical budget across invocation handles; running input reservation retained even when handle closes; output admitted while input reservation remains, then input refunded; drain/release/shutdown retire retained buffers. Close suppresses late publication but does not force backend cancellation or guarantee rollback. Raw invoke remains separately available. No actual ioctl syscall, shell wrapper, errno mapping, native mount, device/VM transport or process RSS proof.
- FS01-D5: reference-derived vectors and synthetic/test-backend witnesses. Rust toolchain unavailable in local environment; no actual Rust-versus-Swift differential. Full upstream compatibility, multipart resources, dynamic skill manifests, automatic subscriptions and actual mount remain open. SDK-backed cache remains disabled pending issue #64 and #65.

## Actual scoped qualification

Debian 13 Linux x86_64, Swift 6.2.1 language mode 6. From Experimental/MCPFilesystem:
`swift test --jobs 2` and `swift test -c release --jobs 2`.
Final Debug/Release exit 0: 31 functions each, including 12 parameter cases in one function, 42 executions/configuration (84 total). Prior 23 functions preserved. New tests: mergedOriginsAreIndependentAndSearchIsCanonical, mergedFileDirectoryCollision, invocationFrameBoundaries, invocationOneShotAndIndependentHandles, invocationBudgetFailureIsTerminalAndRefunded, closingRunningHandleCannotPublishOrDispatchAgain, referenceDerivedLongNamePreimages, longNameKeepsRemoteIdentityAndCollisionFailsClosed.

Debug 001 retained compile RED in combined actor-isolated test assertions; Debug 002 PASS 29 functions; Debug 003 final PASS 31; Release 001 final PASS 31. Exact changed core blobs:
- NamespaceProjection.swift 5a08f5e234db4b813f6251cd6f39658326cac0fd
- VirtualFilesystem.swift 2186070e210bf1da30b598e63737de8c2f8278a5
- MergedNamespace.swift e58fdabb2d2c7a0dc11310047cd8c5eac48b3398
- ToolInvocation.swift 4d1dea9df7acfc266ec4e76e9f85c67b3250499d
- MergedInvocationTests.swift 30d12f4bbbc9afb5e2d061a8679e2e6c5c96a988
- LongNameTests.swift 77f877ac49d85c49fec0226806363d4ae08cc798

Local archive MCPFS-FS01-D-core-evidence.zip: 40325 bytes, SHA-256 6e7cdb479eca07abf7aba429562514d18d0b7205ef9652be4fff1fcaf14ca33b. Internal checksums verified and ZIP integrity checked; all 15 final core files, exact blob hashes, four raw logs and execution receipt. Archive is local evidence only.

Native SDK consumer: sixth real InProcess function realSDKMergedHandleInvocationExactInteger plus two source-authored helper tests (referenceOutputSelectionPreservesJSONKinds with six fixtures and sdkCryptoProviderMatchesIndependentDigest). All SDK adapter tests NOT_COMPILED_OR_RUN on this candidate. Need exact admitted dependency graph and Swift 6.4.2 host. No overlap with RC1 native run.

## SDK feedback and next

Issues #64 (resource envelope), #65 (client lifecycle/subscriptions), #66 (dynamic skill manifests) remain separate SDK owner work. Do not mix changes into an in-flight RC1 source. Rebind the experimental consumer after the sister session admits an exact SDK candidate. Next: review the invocation/namespace surface, prepare reference runtime differential and FS02 actual FUSE capability/adapter; Apple FSKit feasibility remains separate.
