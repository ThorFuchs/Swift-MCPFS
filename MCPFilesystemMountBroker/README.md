# MCPFilesystemMountBroker

One unprivileged foreground mount through the setuid `fusermount3` helper, with verified unmount.

Platforms: Linux.

- Sources: [`Sources/MCPFilesystemMountBroker`](Sources/MCPFilesystemMountBroker)
- Tests: [`Tests`](Tests)
- Reference documentation: the DocC catalog in
  [`Sources/MCPFilesystemMountBroker/MCPFilesystemMountBroker.docc`](Sources/MCPFilesystemMountBroker/MCPFilesystemMountBroker.docc); build it with
  `Scripts/docs.sh MCPFilesystemMountBroker` from the repository root.

[Compare check, doctor and mount](../Examples/03-MultiServerMount/README.md#choose-a-check)
and follow the [private namespace setup](../Examples/Docs/Linux.md#mount-and-inspect).

See the [repository README](../README.md) for installation, usage and the
Linux mount quick start. The notes and scripts this module had before 1.0 are
kept in [`Docs/History/MCPFilesystemMountBroker`](../Docs/History/MCPFilesystemMountBroker).
