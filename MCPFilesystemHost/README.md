# MCPFilesystemHost — current implementation

See [P02-B: shared commands and native mounted surface](../MCPFilesystemRuntime/P02-B.md)
for the current typed grammar, bounds and verification. The portable executable
retains check/doctor/help; mounted commands belong to the separate native runtime.
The original P01-A record below is preserved as historical evidence.

# MCPFilesystemHost — P01-A

**Experimental source candidate. Configuration admission only.** Refs #86 and D5 #85. No RC1 root changes or release admission. This dependency-free slice validates typed mount/server plans before any future host runtime is allowed to create clients, processes or mounts. It performs no credential lookup, network access, subprocess execution or mountpoint inspection. An admitted plan is not a trusted mount or authorization receipt.

## Usage

```sh
swift run swift-mcpfs check https://example.test/mcp /tmp/mcp --resources
swift run swift-mcpfs check stdio:// /tmp/mcp --skills -- /absolute/server arg
swift run swift-mcpfs check /tmp/mcp \
  --server docs https://example.test/mcp --resources --bearer-token-env DOC_TOKEN \
  --server local stdio:// --tools --execute-tools --allow-tool search \
  --command /absolute/server
```

All exposure is off by default. Tool metadata and executable projection are distinct: execution requires both switches and an exact-byte, nonempty per-server allowlist. Only an explicit environment variable name is admitted for HTTPS bearer authentication, and `check` does not read it. URLs with userinfo, query or fragment are deliberately rejected in this slice. No arbitrary mount options. Absolute normalized lexical paths only; real ownership, symlink/race handling, mount identity and actual `ro,nosuid,nodev,default_permissions` enforcement belong to P01-B. STDIO uses literal argv, not shell text. In multi-server syntax `--server` is reserved as a group delimiter (use single-server syntax for an argv containing that literal); tool names beginning with `--` are not expressible in P01-A. Do not pass secrets in argv or endpoint paths. Errors print fixed categories, not user-supplied values. `check` exit 0 means syntax/policy admission only; rejection 64; unimplemented runtime commands 69. No daemon, OS-level permissions, TLS, redirects/proxies, transport lifetime, CLI invocation, or upstream parity is qualified here.

## Portable verification

```sh
swift test --jobs 2
swift test -c release --jobs 2
bash Tools/check-cli.sh .build/debug/swift-mcpfs
bash Tools/check-cli.sh .build/release/swift-mcpfs
```

P01-A uses the existing experimental lane, isolated from the root SDK manifest. Swift tools 6.2, language mode 6. Initial source controls on Linux x86_64 Swift 6.2.1: 10 test functions (27 cases) per configuration; 6 CLI cases per configuration. Native Swift 6.4.2, actual FUSE/transport admission, security review and runtime lifecycle are not run. P01-B must join dedicated transport lifetimes to the existing SDK adapter and Linux descriptor driver, prove owner/mount identity, enforce policy at dispatch and provide deterministic shutdown before claiming operational mounts.
