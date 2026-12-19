# Swift-MCPFS

Experimental (0.x) MCP filesystem for Swift: mounts the resources, tools and
skills of an MCP server as a virtual filesystem, with a Linux FUSE front end
and mount broker. Apache-2.0. No release or tag yet.

## Origin

Imported with full history from `ThorFuchs/Swift-MCP-SDK`,
`Experimental/` on branch `work/mcpfs-rc-w1-product-closure` at `832bab1`.
[Docs/PROVENANCE-commit-map.txt](Docs/PROVENANCE-commit-map.txt) maps the old
commit ids, which the R1–R3 evidence cites, to the ids in this repository.

## Layout

| Directory | Built by | Status |
|---|---|---|
| `MCPFilesystem/` | root `Package.swift` | VFS core, no dependencies |
| `MCPFilesystemHost/` | root `Package.swift` | host configuration, `swift-mcpfs` CLI |
| `MCPFilesystemLinux/` | root `Package.swift` (Linux only) | FUSE session, `mcpfs-fuse-probe`, `mcpfs-invoke` |
| `MCPFilesystemMountBroker/` | root `Package.swift` (Linux only) | mount broker |
| `MCPFilesystemSDK/` | own pre-port manifest | backend adapter, still on Swift-MCP-SDK @832bab1 |
| `MCPFilesystemRuntime/` | own pre-port manifest (Linux only) | `swift-mcpfs-native`, still on Swift-MCP-SDK @832bab1 |

The four core packages never import an MCP SDK. The adapter and the runtime
move onto the official [`modelcontextprotocol/swift-sdk`](https://github.com/modelcontextprotocol/swift-sdk)
`MCP` product in phases M2 and M3 and then join the root manifest.

## Build

    swift test                                   # core, Swift 6.2 or later
    (cd MCPFilesystemSDK && swift test --force-resolved-versions)       # Swift 6.4
    (cd MCPFilesystemRuntime && swift test --force-resolved-versions)   # Swift 6.4, Linux

Keep the clone directory named `Swift-MCPFS`: the pre-port manifests refer to
the root package by that identity. Their committed `Package.resolved` files
hold the pins MCPFS was qualified with (the Swift-MCP-SDK root lock at
`832bab1`); `--force-resolved-versions` fails instead of drifting.

## Qualification scripts

`MCPFilesystemRuntime/Tools/qualification/` and the other `Tools/` scripts
still use `Experimental/...` paths and old commit ids. They are kept as the
record of the R1–R3 campaign and are rebased onto this repository in phase M4.
