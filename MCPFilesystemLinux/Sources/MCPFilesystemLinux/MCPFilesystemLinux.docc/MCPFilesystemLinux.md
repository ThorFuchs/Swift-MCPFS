# ``MCPFilesystemLinux``

The Linux FUSE front end of `MCPFilesystem`.

## Overview

``LinuxFilesystemView`` gives a `VirtualFilesystem` Linux semantics: inodes,
read-only owner-only modes and `user.mcp.*` extended attributes that describe
each file without reading it. ``FuseDescriptorDriver`` serves a view on an
already-mounted `/dev/fuse` descriptor, speaking a restricted subset of the
FUSE 7.31 protocol directly, without libfuse.

``MountedCatalog`` and ``ToolCommand`` work from the other side: they read the
metadata of a mounted catalog, and invoke a tool file through its ioctls.

The driver never mounts or unmounts; a mount owner such as
`LinuxMountBroker` does.

## Topics

### Serving

- ``LinuxFilesystemView``
- ``FuseDescriptorDriver``
- ``FuseSession``
- ``ToolScriptProjection``
- ``LinuxFailure``

### Using a mount

- ``MountedCatalog``
- ``MountedEntry``
- ``MountedSearchResult``
- ``ToolCommand``
- ``ToolCommandResult``
