# MCPFilesystemLinux

The FUSE 7.31 driver on an owned `/dev/fuse` descriptor, the Linux view with `user.mcp.*` extended attributes, mounted-catalog search and tool invocation.

Platforms: Linux.

- Sources: [`Sources/MCPFilesystemLinux`](Sources/MCPFilesystemLinux)
- Tests: [`Tests`](Tests)
- Reference documentation: the DocC catalog in
  [`Sources/MCPFilesystemLinux/MCPFilesystemLinux.docc`](Sources/MCPFilesystemLinux/MCPFilesystemLinux.docc); build it with
  `Scripts/docs.sh MCPFilesystemLinux` from the repository root.

[Inspect a live FUSE mount](../Examples/Docs/Linux.md#mount-and-inspect)
and compare search results with the metadata of each mounted tool.

See the [repository README](../README.md) for installation, usage and the
Linux mount quick start. The notes and scripts this module had before 1.0 are
kept in [`Docs/History/MCPFilesystemLinux`](../Docs/History/MCPFilesystemLinux).
