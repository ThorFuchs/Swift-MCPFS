# ``MCPFilesystemSDK``

The `MCPFilesystem` backend for the official Swift MCP SDK.

## Overview

``SDKFilesystemBackend`` discovers a server's catalog through a connected
`MCP.Client` from [modelcontextprotocol/swift-sdk](https://github.com/modelcontextprotocol/swift-sdk)
and serves the filesystem's reads and tool calls through it. It works with
both protocol eras: the 2025-11-25 handshake and the stateless 2026-07-28
revision.

```swift
let client = Client(name: "my-app", version: "1.0.0")
try await client.connect(transport: transport)
let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
    policy: .init(resources: true, tools: true, skills: true))
let fs = try VirtualFilesystem(mounts: [mount], layout: .hierarchical)
```

Only what the ``SDKProjectionPolicy`` allows is projected. Tools are listed
but run only when named in `allowedTools`. Skill files are verified against
their manifest digests; dynamic skills, whose files can change between reads,
need an explicit opt-in.

To keep resources fresh, set ``SDKResourceOptions/watchURIs`` and run
``SDKFilesystemBackend/monitorResourceChanges(onAcknowledged:onChange:)`` for the
lifetime of the mount. Cached snapshots live only while the server's watch is
acknowledged.

## Topics

### Backend

- ``SDKFilesystemBackend``
- ``SDKProjectionPolicy``
- ``SDKResourceOptions``
- ``SDKProjectionError``
- ``DynamicSkillReadAuthority``
