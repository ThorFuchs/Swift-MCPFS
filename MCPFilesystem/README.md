# MCPFilesystem

The virtual filesystem: frozen catalog, lazy reads, one snapshot per open file, opt-in caching and tool files. No dependencies.

Platforms: macOS, iOS, Linux.

- Sources: [`Sources/MCPFilesystem`](Sources/MCPFilesystem)
- Tests: [`Tests`](Tests)
- Reference documentation: the DocC catalog in
  [`Sources/MCPFilesystem/MCPFilesystem.docc`](Sources/MCPFilesystem/MCPFilesystem.docc); build it with
  `Scripts/docs.sh MCPFilesystem` from the repository root.

Compare [lazy reads](../Examples/01-HelloFilesystem/README.md) with
[reads across a resource update](../Examples/04-SnapshotAndWatch/README.md).

See the [repository README](../README.md) for installation, usage and the
Linux mount quick start. The notes and scripts this module had before 1.0 are
kept in [`Docs/History/MCPFilesystem`](../Docs/History/MCPFilesystem).
