# ``MCPFilesystemRuntime``

Mounts MCP servers over HTTP as a Linux FUSE filesystem.

## Overview

``LinuxHTTPMountRuntime`` connects the pieces: for every admitted server it
opens its own HTTP client, an `AsyncHTTPClientTransport` from
[swift-mcp-extensions](https://github.com/ThorFuchs/swift-mcp-extensions) and
an official `MCP.Client`, discovers the catalog, builds the filesystem view,
asks the mount owner for a FUSE descriptor and serves it until the session
ends, a watch ends or the task is cancelled.

```swift
let broker = try LinuxMountBroker(plan: plan)
let receipt = try await LinuxHTTPMountRuntime.run(plan: plan,
    credential: { ProcessInfo.processInfo.environment[$0] },
    mountOwner: { _ in
        let handoff = try await broker.acquire()
        return LinuxMountHandoff(descriptor: handoff.descriptor, finalize: handoff.finalize)
    })
```

The `swift-mcpfs-native` executable does exactly this from the command line.

## Topics

- ``LinuxHTTPMountRuntime``
- ``LinuxMountHandoff``
- ``RuntimeBindingError``

