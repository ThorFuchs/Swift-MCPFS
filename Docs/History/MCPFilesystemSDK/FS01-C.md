# Swift MCPFS — FS01-C: semantic compatibility core

**Status:** SOURCE_CANDIDATE / PORTABLE_CORE_DEBUG_RELEASE_PASS / SDK_ADAPTER_NATIVE_NOT_RUN / REFERENCE_RUNTIME_NOT_RUN / REVIEW_REQUIRED.

Exact parent: `d6a885007a2253da2464b06c55d99970de3bdcdd`, tree `d4e221433ccb8ce4cd924b6582262ee0f29e9cb2` (PR #62). Independent experimental lane; no RC1 root source, product, manifest, lock, reference or workflow edits. Reference authority: [OpenAI MCPFS initial public release](https://github.com/openai/mcpfs/tree/48b359f59fb58b7d679594d42dadaa205fd2e62c), specifically vfs/src/tree.rs, cache.rs and README. Apache-2.0 reference; independent Swift implementation of selected observable rules, not wholesale source port or reference runtime admission.

## Implemented contracts

- FS01-C1: opt-in hierarchical named-server layout; default flat layout retained for earlier consumers. Byte-exact UTF-8 percent encoding, reserved markers, opaque URI and empty segments, query/fragment suffix, and prefix-file relocation to ~value. Separate resource and skill paths select the same verified read kind, no raw bypass. ASCII paths, deterministic for a frozen catalog. Projected directories, paths, alias rows, original identities and metadata charged to logical limits. Overlong components (255 encoded bytes) and relative paths (3000 bytes) fail closed instead of hashing. No merged namespace, hard-link/inode implementation, case-insensitive OS admission, directory-MIME projection or reference long-name hashing yet.
- FS01-C2: fixed skill claims must be byte-exact, contained, have valid lowercase SHA-256 declaration and nonnegative bounded size, and include their root. Shared declarations must agree on size/digest; deepest declaring root is selected independent of listing order. Every root/file claim is charged (including repetitions across manifests); transactional admission, no partial authority publication on failure. Enclosing fixed manifests must contain every nested file. SDK adapter retains the original selected SkillEntry and delegates actual byte/frontmatter verification to SkillsClient.load/file. Dynamic manifests and non-skill-scheme declarations remain unsupported by this adapter. No automatic execution of downloaded skills.
- FS01-C3: cache off unless both host policy and backend TTL opt in; default 256 entries / 16 MiB logical charged bytes / max 30 s. Exact mount/kind/URI cache keys; skill aliases share the verified read kind. LRU, monotonic expiry, zero/nil TTL no admission, newest-started fetch wins, invalidation detaches pending publications. Tool dispatch invalidates the mount before and after the remote operation (including error); existing handles preserve owned snapshots. No cache-hit authorization check; host must retire the entire VFS on authorization-context changes and control invalidations. No promise of freshness during an in-flight tool, no fetch coalescing, subscription watch tasks or process RSS guarantee. Current SDK adapter deliberately uses default uncached readSnapshot: public Client.readResource returns decoded content entries, not a resource result envelope with TTL/cacheScope. Do not invent TTL. That is a public consumer-seam review topic, not a verified SDK defect.
- FS01-C4: local case-insensitive name/description search with kind filters, sorted path results, canonical SKILL.md projections only. Search never dispatches remote calls. Adapter supplies advertised names/descriptions. Tool files are still metadata, invoke accepts explicit JSON object and returns full result envelope through existing FS01-B contract. No Bash wrapper, CLI argument schema mapping, selected stdout result or Linux ioctl ABI yet.
- FS01-C5: twelve URI vectors derived from exact upstream source. They are executed against Swift only, not a differential run of Rust. Prefix collision, encoding bounds, alias, cache and skill authority witnesses independently tested. No claim of full OpenAI namespace or ABI compatibility.

## Actual scoped core qualification

Environment Debian 13 Linux x86_64; Swift 6.2.1, language mode 6. From Experimental/MCPFilesystem:
`swift test --jobs 2` and `swift test -c release --jobs 2`.
Final Debug and Release exit 0: 23 test functions each, one function has 12 parameter cases; 34 executions per configuration, 68 total. Prior ten functions preserved. New functions: referenceDerivedURIPaths (12 vectors), boundedComponentsAndReservedNames, hierarchyAndVerifiedAliases, hierarchyOrderAndCollisionBudget, localSearchUsesAdvertisedMetadataAndCanonicalSkillPath, cacheExpiryAdmissionAndEviction, staleFetchCannotRepublishAndMountsAreIsolated, cacheAliasesOpenSnapshotsAndToolInvalidation, cacheRequiresBothOptIns, invalidationDetachesSuspendedOpenFromCachePublication, sharedSkillAuthorityIsDeepestAndOrderIndependent, sharedSkillConflictsAreAtomicAndCountEveryClaim, fixedSkillManifestRequiresContainedValidCompleteClaims.

All six logs preserved. Earlier Debug 001 PASS (18 functions), Debug 002 compile RED (actor isolation in search assertions), Debug 003 PASS (22 functions); final Debug 004 PASS. Initial Release 001 interrupted by execution timeout; no terminal test receipt. Final Release 002 PASS. No reuse of an earlier result as final evidence.

| Log | Bytes | SHA-256 |
|---|---:|---|
| debug-001.log | 6093 | c52ba8f9be3959d1f79166dbfccc28de724cc34775756c76d195f4c43aba50d9 |
| debug-002.log | 10789 | f178ef6bb9fb3a1759d194c0b366687ce401efb4dcdac096bd683e090f1d6cfb |
| debug-003.log | 6002 | d5c052473601ff52e59ab394c0ed59d2777435decd43d9431623b634070b55ba |
| debug-004.log | 6021 | b74b97548f0e4f8a60a64b02a59dfdcb0d58b298b4ec72d812a8dc616548bbde |
| release-001.log | 155 | abe09d728c2ba788c89cc42708c0b57a5f9331b699f29e1e1b6f10e9f2f08c76 |
| release-002.log | 6052 | fac718f664db449931e2f68825973e881056e91446a05df1674490ef410742aa |

Final tested core Git blob inventory:
| Path relative to Experimental/MCPFilesystem | Git blob |
|---|---|
| Package.swift | a9ff0b800b190cd76e0797d86f40a6bca1b3e518 |
| Sources/MCPFilesystem/CatalogDiscoveryBudget.swift | c2e15c9eadea9149b046c67eff769487e573d0e2 |
| Sources/MCPFilesystem/FixedSkillAuthority.swift | 54e26e6b5f92163229038d261cf8b36df2b61c74 |
| Sources/MCPFilesystem/NamespaceProjection.swift | b35c2d8a7e0a5cf863b2035904a8ff15e7d16196 |
| Sources/MCPFilesystem/SnapshotCache.swift | b0e705ced749bf4a030f248bfbe1dd1c67ca5d38 |
| Sources/MCPFilesystem/VirtualFilesystem.swift | b3499e15341491f098a66174c58eafb95577fea4 |
| Tests/MCPFilesystemTests/CatalogDiscoveryBudgetTests.swift | ee249d10a7ab6cbaa46423f633d53fa1c3df0a2f |
| Tests/MCPFilesystemTests/FixedSkillAuthorityTests.swift | f10761108a860402fd9f1d3284cead7aaeb01054 |
| Tests/MCPFilesystemTests/NamespaceProjectionTests.swift | e6e57e0274ba60e693676898176eb7118ce53def |
| Tests/MCPFilesystemTests/SnapshotCacheTests.swift | 68f2dd4da3901b0ed44c36c49999c724fcffdb91 |
| Tests/MCPFilesystemTests/VirtualFilesystemTests.swift | 9a2a7d905f6f1afbe349628ab0242bd0b2e3d3a9 |

Local return archive MCPFS-FS01-C-core-evidence.zip: 30,936 bytes; SHA-256 ebd3e779edf549ccc9d2ad51c867e63b9b498bcb0efc87adc5de53309fc6a09b. Internal checksum verification and ZIP integrity completed; archive contains final core source, logs, receipts and hashes, not SDK adapter execution.

## Native SDK consumer — NOT COMPILED OR RUN

Adapter blob `97c5438b979e64397b6898d7d71b655e83a13356`, fixture/test blob `0719942581fc7dd88f5dfed887cbef07b9a0f1f4`. Previous four public-SDK integration functions retained, fifth realSDKHierarchicalNestedSkillProjection added: paginated outer/inner manifests, common files, both verified aliases, supporting binary bytes, local search and raw-read denial. No native compile/test, actual wire/provider or SDK graph claim. Root candidate still has unadmitted dependency graph; rebind on a reviewed integrated RC1 baseline, inspect all actual lock and checkout identities, use Swift 6.4.2 and a reserved independent host window. Do not reclassify the prior historical native evidence. No CI dispatch, merge or release authorization.

## Next dependency-ready work

Complete FS01-C compatibility residuals: reference-derived merged namespace and long-name policies; exact upstream differential fixture; resource envelope/TTL and subscription ownership decision (review SDK API needs without changing root RC1); multipart/resource-directory behavior; tool output selection and explicit invocation/CLI framing with tests. Then FS02 Linux FUSE / FS03 Apple FSKit feasibility. FS00 original reference interoperability remains separately admissible. No OS mount or production security claim.
