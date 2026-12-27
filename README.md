<!-- swift-banner:start -->
<h1 align="center" id="swift-mcpfs">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Docs/Identity/compact/dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="Docs/Identity/compact/light.svg">
    <img alt="Swift MCPFS" src="Docs/Identity/compact/light.png" width="100%">
  </picture>
</h1>
<!-- swift-banner:end -->

[![Release](https://img.shields.io/github/v/release/ThorFuchs/Swift-MCPFS?sort=semver)](https://github.com/ThorFuchs/Swift-MCPFS/releases)
[![Documentation](https://img.shields.io/badge/documentation-website-9A461D)](https://thorfuchs.github.io/Swift-MCPFS/)
[![CI](https://github.com/ThorFuchs/Swift-MCPFS/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/ThorFuchs/Swift-MCPFS/actions/workflows/ci.yml)
[![Examples](https://github.com/ThorFuchs/Swift-MCPFS/actions/workflows/examples.yml/badge.svg?branch=main)](https://github.com/ThorFuchs/Swift-MCPFS/actions/workflows/examples.yml)
[![Swift 6.2+](https://img.shields.io/badge/Swift-6.2%2B-F05138?logo=swift&logoColor=white)](https://www.swift.org)
[![Platforms](https://img.shields.io/badge/platforms-Linux%20%7C%20macOS%20%7C%20iOS-lightgrey)](#what-you-get)
[![MCP](https://img.shields.io/badge/MCP-2025--11--25%20%7C%202026--07--28-blue)](https://modelcontextprotocol.io/specification)
[![License](https://img.shields.io/github/license/ThorFuchs/Swift-MCPFS)](LICENSE)

Mount the resources, tools and skills of [MCP](https://modelcontextprotocol.io)
servers as a filesystem, in Swift. Built on the official
[Swift MCP SDK](https://github.com/modelcontextprotocol/swift-sdk), with a Linux
FUSE front end that needs no root and no libfuse.

```
~/mcp/demo/
├── resources/
│   └── docs/guide/intro.md      ← docs://guide/intro.md, read on open
├── skills/
│   └── code-review/
│       ├── SKILL.md
│       └── references/checklist.md
└── tools/
    └── search                   ← the tool's definition; runs only if allowed
```

Any program that reads files (`cat`, `grep`, an editor, an agent's file tools)
can then work with what an MCP server offers, without speaking MCP.

**Status: 1.0.1.** The public API follows [semantic versioning](https://semver.org):
no breaking change before 2.0. See [CHANGELOG.md](CHANGELOG.md).

## Contents

- [Run the examples](#run-the-examples)
- [Highlights](#highlights)
- [What you get](#what-you-get)
- [Requirements](#requirements)
- [Use it as a library](#use-it-as-a-library)
- [Mount a server on Linux](#mount-a-server-on-linux)
- [Documentation](#documentation)
- [Build and test](#build-and-test)
- [Related projects](#related-projects)
- [History](#history)
- [Contributing and security](#contributing-and-security)
- [License](#license)

## Run the examples

Use Swift 6.2.3+ on Linux or macOS 15+. The examples use the SDK in this
checkout and were added after the 1.0.0 tag. Start on `main` and run the
commands from the repository root.

```sh
git clone https://github.com/ThorFuchs/Swift-MCPFS.git
cd Swift-MCPFS
swift run --package-path Examples --force-resolved-versions hello-filesystem
```

The first build fetches Swift dependencies. The program itself runs offline.
Look for `/tools/garden:echo` and `/tools/library:echo`, then the text
`First seedlings in plot seven.` Both servers run in memory.

| Try it | What you can do |
| --- | --- |
| [01 Hello filesystem](Examples/01-HelloFilesystem/README.md) | Search two catalogs and read one resource. |
| [02 Public servers](Examples/02-PublicServers/README.md) | Filter metadata from an HTTPS server without invoking tools. |
| [03 Multi-server mount](Examples/03-MultiServerMount/README.md) | Check a Linux mount plan offline, then optionally mount through FUSE. |
| [04 Snapshot and watch](Examples/04-SnapshotAndWatch/README.md) | See why a handle keeps revision 1 while a new open sees revision 2. |
| [05 MCPFS Browser Sample](Examples/05-MCPFSBrowser/README.md) | Browse the first example's catalog in a SwiftUI window on macOS. |

See the [examples guide](Examples/README.md) for platform requirements,
network access, source walkthroughs and tests.

## Highlights

- **Official SDK.** Uses `MCP.Client` from the
  [official Swift MCP SDK](https://github.com/modelcontextprotocol/swift-sdk) 1.x,
  for both protocol eras: the 2025-11-25 handshake and the stateless
  2026-07-28 revision.
- **Safe by default.** Resources, tools and skills are each off until the host
  enables them; a tool runs only if the host allows it by name, and a broker
  mount never runs tools.
- **Consistent reads.** The catalog is frozen at mount time and every open file
  reads one immutable snapshot; caching is opt-in and follows the server's
  resource watches.
- **Rootless Linux mounts.** Its own FUSE 7.31 driver on an owned `/dev/fuse`
  descriptor, mounted through the system's `fusermount3`; no libfuse and no
  root.
- **Documented and tested.** DocC for every public API, more than 200 tests
  with over 90 % line coverage per module, CI on Linux x86_64 and ARM64 and on
  macOS, including real kernel mounts.

## What you get

| Product | Platforms | What it is |
|---|---|---|
| `MCPFilesystem` | macOS, iOS, Linux | The virtual filesystem: frozen catalog, lazy reads, one snapshot per open file, opt-in caching, tool files. No dependencies. |
| `MCPFilesystemSDK` | macOS, iOS, Linux | The backend for the official `MCP.Client`: resources, template grants, tools, fixed and dynamic skills, resource watches. Both protocol eras (2025-11-25 handshake, 2026-07-28 stateless). |
| `MCPFilesystemHost` | macOS, iOS, Linux | Mount plans, the command-line grammar, HTTP admission and the mount lifecycle. |
| `MCPFilesystemLinux` | Linux | FUSE 7.31 driver on an owned `/dev/fuse` descriptor, Linux view with `user.mcp.*` extended attributes, mounted-catalog search and tool invocation. |
| `MCPFilesystemMountBroker` | Linux | One unprivileged foreground mount through the setuid `fusermount3` helper, with verified unmount. |
| `MCPFilesystemRuntime` | Linux | Mounts HTTP servers end to end: `AsyncHTTPClientTransport` from [Swift-MCP-Extensions](https://github.com/ThorFuchs/Swift-MCP-Extensions), the official client and the FUSE driver. |
| `swift-mcpfs-native` | Linux | The command line for all of the above. |
| `swift-mcpfs` | macOS, iOS, Linux | The portable command line: `check`, `doctor` (Linux) and `help`. |

## Requirements

- Swift 6.2 or later (CI: 6.2.3 and 6.4.2 on Linux x86_64 and ARM64, Xcode 26 on macOS).
- For mounting on Linux: a non-root user, read/write access to `/dev/fuse` and
  the `fuse3` package (`/usr/bin/fusermount3`).

## Use it as a library

Declare the products you import in your package manifest. The following
target uses the official MCP client and both Swift-MCPFS libraries.

```swift
dependencies: [
    .package(url: "https://github.com/ThorFuchs/Swift-MCPFS.git", from: "1.0.1"),
    .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.0.0"),
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "MCP", package: "swift-sdk"),
        .product(name: "MCPFilesystem", package: "Swift-MCPFS"),
        .product(name: "MCPFilesystemSDK", package: "Swift-MCPFS"),
    ]),
]
```

Pass a connected client dedicated to this filesystem. Its owner disconnects
it after the function returns or throws. For a complete connection and
shutdown sequence, see [LocalCatalog.swift](Examples/Sources/SampleKit/LocalCatalog.swift).

```swift
import MCP
import MCPFilesystem
import MCPFilesystemSDK

func listCatalog(client: Client) async throws {
    let mount = try await SDKFilesystemBackend.discover(
        name: "demo", client: client,
        policy: .init(resources: true, tools: true, skills: true)
    )
    let fs = try VirtualFilesystem(mounts: [mount], layout: .hierarchical, hashing: .sdkSHA256)
    do {
        print(try await fs.list("/demo"))
    } catch {
        await fs.shutdown()
        throw error
    }
    await fs.shutdown()
}
```

## Mount a server on Linux

For a working two-server example, [check the plan offline](Examples/03-MultiServerMount/README.md#check-the-plan-offline)
or [verify a live mount and unmount](Examples/Docs/Linux.md#mount-and-inspect).
The live script searches the mounted catalogs and inspects entries in the
same private mount namespace as the broker.

For your own endpoint, build the binary in your normal shell. The broker
refuses shared mount propagation, common on systemd hosts. Use a private
namespace and drop privileges before starting the broker.

```sh
swift build -c release --product swift-mcpfs-native --force-resolved-versions
sudo unshare --mount --propagation private -- \
    setpriv --reuid "$(id -u)" --regid "$(id -g)" --init-groups \
    env -i HOME="$HOME" USER="$(id -un)" PATH=/usr/bin:/bin bash
```

In that shell, replace the example URL with a trusted endpoint. Use a new,
empty mountpoint and an owner-private parent directory, both with mode 0700.

```sh
endpoint=https://mcp.example.com/mcp
mkdir -m 700 -p ~/mcp && mkdir -m 700 ~/mcp/demo
.build/release/swift-mcpfs-native check "$endpoint" ~/mcp/demo --resources --skills
.build/release/swift-mcpfs-native mount "$endpoint" ~/mcp/demo --resources --skills
```

The broker stays in the foreground. Stop it with Ctrl-C to unmount.
For authentication, set `DEMO_TOKEN` inside the private shell and pass
`--bearer-token-env DEMO_TOKEN` to the mount command. Keep tokens out of URLs.

`swift-mcpfs-native help mount` lists every option, including several
servers under one mountpoint, watched and cached resources, and template
grants. HTTPS is required except for literal loopback addresses. With `--tools`, the broker lists tool
definitions without granting execution.

## Documentation

The [website](https://thorfuchs.github.io/Swift-MCPFS/) has an example with its output and the API
reference of every module, for the newest release.

Every public declaration is documented, and each library has a DocC catalog
with an overview and topic groups:

| Library | Catalog |
|---|---|
| `MCPFilesystem` | [MCPFilesystem.docc](MCPFilesystem/Sources/MCPFilesystem/MCPFilesystem.docc) |
| `MCPFilesystemSDK` | [MCPFilesystemSDK.docc](MCPFilesystemSDK/Sources/MCPFilesystemSDK/MCPFilesystemSDK.docc) |
| `MCPFilesystemHost` | [MCPFilesystemHost.docc](MCPFilesystemHost/Sources/MCPFilesystemHost/MCPFilesystemHost.docc) |
| `MCPFilesystemLinux` | [MCPFilesystemLinux.docc](MCPFilesystemLinux/Sources/MCPFilesystemLinux/MCPFilesystemLinux.docc) |
| `MCPFilesystemMountBroker` | [MCPFilesystemMountBroker.docc](MCPFilesystemMountBroker/Sources/MCPFilesystemMountBroker/MCPFilesystemMountBroker.docc) |
| `MCPFilesystemRuntime` | [MCPFilesystemRuntime.docc](MCPFilesystemRuntime/Sources/MCPFilesystemRuntime/MCPFilesystemRuntime.docc) |

Build the archives locally with `Scripts/docs.sh` (all libraries, warnings are
errors) or `Scripts/docs.sh MCPFilesystemSDK` (one library); they land in
`.build/docs`.

## Build and test

The SDK and the [examples](Examples/README.md#build-and-test) have separate
manifests and lockfiles. Run both test suites from the repository root.

```sh
swift test --force-resolved-versions
swift test --package-path Examples --force-resolved-versions
```

Both commands use the committed dependency versions. The real-mount tests
(`RealMountTests`) need a non-root user, `/dev/fuse` and a private mount
namespace. If any requirement is missing, the tests skip and say why.
[CONTRIBUTING.md](CONTRIBUTING.md#build-and-test) shows how to run them. CI
runs them on x86_64 and ARM64.

## Related projects

- [modelcontextprotocol/swift-sdk](https://github.com/modelcontextprotocol/swift-sdk):
  the official Swift SDK for the Model Context Protocol, which Swift-MCPFS
  builds on.
- [ThorFuchs/Swift-MCP-Extensions](https://github.com/ThorFuchs/Swift-MCP-Extensions):
  add-ons for the official SDK (AsyncHTTPClient transport, Hummingbird HTTP
  host, SQLite task store, observability, ServiceLifecycle, JSON Schema
  validation). Swift-MCPFS uses its HTTP client transport.
- [Model Context Protocol](https://modelcontextprotocol.io): the specification
  and the [list of SDKs](https://modelcontextprotocol.io/docs/sdk).
- [openai/mcpfs](https://github.com/openai/mcpfs): a Rust implementation of the
  same idea, MCP servers as a read-only filesystem over FUSE or virtio-fs.

## History

The code started in `ThorFuchs/Swift-MCP-SDK` under `Experimental/` and was
imported here with its history. [Docs/History](Docs/History) keeps that
campaign's notes and qualification scripts, and
[PROVENANCE-commit-map.txt](Docs/History/PROVENANCE-commit-map.txt) maps the
old commit ids, which the R1–R3 qualification evidence cites, to the ids in
this repository.

## Contributing and security

Issues and pull requests are welcome; see [CONTRIBUTING.md](CONTRIBUTING.md)
and the [Code of Conduct](CODE_OF_CONDUCT.md). Report vulnerabilities
privately as described in [SECURITY.md](SECURITY.md).

## License

Apache License 2.0. See [LICENSE](LICENSE).
