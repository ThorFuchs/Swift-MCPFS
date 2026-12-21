# Swift-MCPFS examples

Use Swift 6.2.3 or later and run every command from the [SDK root](../README.md).
The first build fetches public dependencies. Examples 01, 04 and 05 then work
offline. Start with the same catalog in a terminal and a window.

```sh
swift run --package-path Examples hello-filesystem
swift run --package-path Examples mcpfs-browser  # macOS 15 or later
```

| Example and source | Platform and network | Try it from the SDK root |
| --- | --- | --- |
| [01 Hello filesystem](01-HelloFilesystem/Hello.swift) | Linux or macOS, offline | `swift run --package-path Examples hello-filesystem` |
| [02 Public servers](02-PublicServers/PublicServers.swift) | Linux or macOS, offline help and optional HTTPS | `swift run --package-path Examples public-servers --help` |
| [03 Multi-server mount](03-MultiServerMount/mount.sh) | Linux, offline plan and optional live FUSE | `swift build --product swift-mcpfs-native` then [check the plan](Docs/Linux.md#validate-the-plan) |
| [04 Snapshot and watch](04-SnapshotAndWatch/SnapshotWatch.swift) | Linux or macOS, offline | `swift run --package-path Examples snapshot-watch` |
| [05 MCPFS Browser Sample](05-MCPFSBrowser/BrowserApp.swift) | macOS 15 or later, offline | `swift run --package-path Examples mcpfs-browser` |

The [example package](Package.swift) uses the parent directory for
`MCPFilesystem` and `MCPFilesystemSDK` and pins the [official Swift MCP SDK](https://github.com/modelcontextprotocol/swift-sdk/tree/1.0.0)
to 1.0.0. The examples postdate the Swift-MCPFS 1.0.0 release.
Run `swift test --package-path Examples --force-resolved-versions` on either
platform. The [example lockfile](Package.resolved) includes Linux transport
and TLS pins. Keep that complete set when resolving on macOS, which can
prune Linux-only dependencies.

## From an SDK client to a SwiftUI selection

1. [LocalServers](Sources/SampleKit/LocalServers.swift) creates a garden and a library in memory. [LocalCatalog.open](Sources/SampleKit/LocalCatalog.swift) connects a client to each over paired SDK transports.
2. Discovery projects each catalog with an empty tool allowlist. The merged virtual filesystem supplies entry descriptors, including paths and origins. In [Hello](01-HelloFilesystem/Hello.swift), compare `/tools/garden:echo` and `/tools/library:echo`. Only the final read of **Field notes** requests the text. In the window, search for **echo** and compare the source labels.
3. [CatalogView](05-MCPFSBrowser/CatalogView.swift) tags each list row with its path. Selecting **Field notes** opens a text snapshot. **Book loans** opens JSON. Select **count-books** to read the skill. Selecting a tool reads its definition.
4. [Browser](05-MCPFSBrowser/Browser.swift) checks for stale selections before displaying the result. [Read.swift](Sources/SampleKit/Read.swift) releases the file handle. Quitting the window waits for the filesystem, both clients and both servers to stop.

The Mac workflow runs the sample with `--verify` to exercise the launched window's search and selection bindings and wait for shutdown. For a hands-on check, repeat the steps above and close the last window. Try Command-Q on a second launch.

## Optional HTTPS discovery

Only pass an endpoint you trust. Discovery sends client information and catalog requests. The second argument filters metadata locally. The command accepts no credentials, query string or fragment in the endpoint.

```sh
swift run --package-path Examples public-servers https://developers.openai.com/mcp search
```

The service and its inventory can change. Network failure leaves the offline exercises available. The [tests](Tests/SampleKitTests) use paired transports to check successful shutdown, timeout and cancellation without relying on a public service.

## Snapshots and mounts

[WatchDemo](Sources/SampleKit/WatchDemo.swift) waits for the subscription,
opens revision 1 and sends a change notification. Invalidation affects the
next open. The original handle still reads revision 1 and reopening reads
revision 2. The demo releases the handle and stops the monitor.

The [Linux guide](Docs/Linux.md) separates offline configuration checks
from the opt-in [kernel mount test](03-MultiServerMount/qualify.sh).
Only the live test needs FUSE and access to both public services.

[Apache License 2.0](../LICENSE)
