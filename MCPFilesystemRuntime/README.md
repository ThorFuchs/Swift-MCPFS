# MCPFilesystemRuntime

Mounts HTTP MCP servers end to end with `AsyncHTTPClientTransport`, the official client and the FUSE driver. Also the `swift-mcpfs-native` command line.

Platforms: Linux.

- Sources: [`Sources/MCPFilesystemRuntime`](Sources/MCPFilesystemRuntime)
- Tests: [`Tests`](Tests)
- Reference documentation: the DocC catalog in
  [`Sources/MCPFilesystemRuntime/MCPFilesystemRuntime.docc`](Sources/MCPFilesystemRuntime/MCPFilesystemRuntime.docc); build it with
  `Scripts/docs.sh MCPFilesystemRuntime` from the repository root.

[Mount two HTTPS catalogs](../Examples/03-MultiServerMount/README.md)
with the native CLI. The [live check](../Examples/Docs/Linux.md#mount-and-inspect)
also verifies shutdown and unmount.

See the [repository README](../README.md) for installation, usage and the
Linux mount quick start. The notes and scripts this module had before 1.0 are
kept in [`Docs/History/MCPFilesystemRuntime`](../Docs/History/MCPFilesystemRuntime).
