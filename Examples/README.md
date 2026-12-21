[Swift-MCPFS](../README.md) / Examples

# Swift-MCPFS examples

Start with two in-memory servers. Then take the same catalog into SwiftUI,
watch a resource change, or connect to a real service. All five examples
use the SDK in this checkout.

## First run

Use Swift 6.2.3+ on Linux or macOS 15+. Run every command from the
**repository root**, the directory containing `Examples/`. The examples
landed after the 1.0.0 tag. For a fresh checkout, use
[the instructions on the SDK homepage](../README.md#run-the-examples).

```sh
swift run --package-path Examples --force-resolved-versions hello-filesystem
```

SwiftPM fetches dependencies on the first build. Look for an `echo` path
from **garden**, another from **library** and the final line
`First seedlings in plot seven.` You have just searched metadata across
two servers and opened a single resource.

## Choose an example

Each guide includes a command, expected output and links to the implementation.
The network column describes what happens after the build.

| Guide | What you will learn | Platform | Network |
| --- | --- | --- | --- |
| [01 Hello filesystem](01-HelloFilesystem/README.md) | Distinguish duplicate names and read a resource on demand. | Linux, macOS | Offline |
| [02 Public servers](02-PublicServers/README.md) | Discover a catalog over HTTPS and filter paths locally. | Linux, macOS | Offline help, live discovery |
| [03 Multi-server mount](03-MultiServerMount/README.md) | Validate a broker plan and inspect a real mount. | Linux | Offline plan, optional live FUSE |
| [04 Snapshot and watch](04-SnapshotAndWatch/README.md) | Compare a retained handle with a newly opened snapshot. | Linux, macOS | Offline |
| [05 MCPFS Browser Sample](05-MCPFSBrowser/README.md) | Bind a SwiftUI selection to a path and preview text, JSON and a skill. | macOS | Offline |

## Build and test

```sh
swift build --package-path Examples --force-resolved-versions
swift test --package-path Examples --force-resolved-versions
```

The [example package](Package.swift) builds the three command-line clients,
[SampleKit](Sources/SampleKit) and, on macOS, the SwiftUI browser.
The [offline tests](Tests/SampleKitTests) use paired transports.
Example 03 uses a separate executable from the root package.
[Check its plan on Linux](03-MultiServerMount/README.md#check-the-plan-offline).

The [Examples workflow](../.github/workflows/examples.yml) also runs the
command-line checks on Linux and [opens and verifies the SwiftUI window](05-MCPFSBrowser/README.md#verify-the-window-automatically)
on macOS. The [live mount check](Docs/Linux.md#mount-and-inspect) is opt-in.

## How the examples share code

- [LocalCatalog.swift](Sources/SampleKit/LocalCatalog.swift) connects the
  [in-memory servers](Sources/SampleKit/LocalServers.swift) for 01 and 05.
  Both use [Read.swift](Sources/SampleKit/Read.swift) to read and release
  a snapshot. Example 04 reuses that helper after a notification.
- [HTTPS.swift](Sources/SampleKit/HTTPS.swift) handles remote discovery for
  02. See [Linux transport settings](Docs/Linux.md#public-client-transport)
  for proxy and certificate options.
- SwiftPM resolves `Swift-MCPFS` from `..` and pins the
  [official Swift MCP SDK](https://github.com/modelcontextprotocol/swift-sdk/tree/1.0.0)
  to 1.0.0. Keep the parent checkout intact. Copying just `Examples/`
  breaks the local dependency.

When updating the [example lockfile](Package.resolved), preserve the Linux
transport and TLS pins. Resolving on macOS alone can prune those packages.
See [Contributing](../CONTRIBUTING.md#working-on-examples) for checks.

[Apache License 2.0](../LICENSE)
