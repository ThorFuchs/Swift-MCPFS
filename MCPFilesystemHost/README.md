# MCPFilesystemHost

Mount plans, the command-line grammar, HTTP admission and the mount lifecycle. Also the portable `swift-mcpfs` command line.

Platforms: macOS, iOS, Linux.

- Sources: [`Sources/MCPFilesystemHost`](Sources/MCPFilesystemHost)
- Tests: [`Tests`](Tests)
- Reference documentation: the DocC catalog in
  [`Sources/MCPFilesystemHost/MCPFilesystemHost.docc`](Sources/MCPFilesystemHost/MCPFilesystemHost.docc); build it with
  `Scripts/docs.sh MCPFilesystemHost` from the repository root.

[Validate a two-server plan](../Examples/03-MultiServerMount/README.md#check-the-plan-offline)
on Linux without opening a connection or mounting a filesystem.

See the [repository README](../README.md) for installation, usage and the
Linux mount quick start. The notes and scripts this module had before 1.0 are
kept in [`Docs/History/MCPFilesystemHost`](../Docs/History/MCPFilesystemHost).
