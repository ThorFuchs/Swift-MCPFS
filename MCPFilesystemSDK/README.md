# MCPFilesystemSDK

The `MCPFilesystem` backend for the official `MCP.Client`: resources, template grants, tools, fixed and dynamic skills and resource watches, for both protocol eras.

Platforms: macOS, iOS, Linux.

- Sources: [`Sources/MCPFilesystemSDK`](Sources/MCPFilesystemSDK)
- Tests: [`Tests`](Tests)
- Reference documentation: the DocC catalog in
  [`Sources/MCPFilesystemSDK/MCPFilesystemSDK.docc`](Sources/MCPFilesystemSDK/MCPFilesystemSDK.docc); build it with
  `Scripts/docs.sh MCPFilesystemSDK` from the repository root.

Follow [in-memory discovery](../Examples/01-HelloFilesystem/README.md),
[HTTPS discovery](../Examples/02-PublicServers/README.md) or
[resource watches](../Examples/04-SnapshotAndWatch/README.md). The
[SwiftUI browser](../Examples/05-MCPFSBrowser/README.md) shows how a client
can use the same descriptors for search and selection.

See the [repository README](../README.md) for installation, usage and the
Linux mount quick start. The notes and scripts this module had before 1.0 are
kept in [`Docs/History/MCPFilesystemSDK`](../Docs/History/MCPFilesystemSDK).
