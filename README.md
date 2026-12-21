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
[![CI](https://github.com/ThorFuchs/Swift-MCPFS/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/ThorFuchs/Swift-MCPFS/actions/workflows/ci.yml)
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

**Status: 1.0.0.** The public API follows [semantic versioning](https://semver.org):
no breaking change before 2.0. See [CHANGELOG.md](CHANGELOG.md).

## Contents

- [Run the examples](Examples/README.md)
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

Start with two in-memory servers and one lazy read. On macOS 15 or later,
open the same catalog in SwiftUI. Run these from the root of this checkout
with Swift 6.2.3 or later.

```sh
swift run --package-path Examples hello-filesystem
swift run --package-path Examples mcpfs-browser  # macOS only
```

[All five examples](Examples/README.md) use the local SDK. Try HTTPS
discovery, check a Linux mount plan offline or watch a snapshot survive
a resource change. The examples were added after the 1.0.0 tag.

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

```swift
dependencies: [
    .package(url: "https://github.com/ThorFuchs/Swift-MCPFS.git", from: "1.0.0"),
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "MCPFilesystemSDK", package: "Swift-MCPFS"),
    ]),
]
```

```swift
import MCP
import MCPFilesystem
import MCPFilesystemSDK

let client = Client(name: "my-app", version: "1.0.0")
try await client.connect(transport: transport)
let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
    policy: .init(resources: true, tools: true, skills: true))
let fs = try VirtualFilesystem(mounts: [mount], layout: .hierarchical)
print(try await fs.list("/demo"))
```

## Mount a server on Linux

The broker refuses a mountpoint whose parent mount propagates to other mount
namespaces, which is the default on most systemd hosts
(`findmnt -n -o PROPAGATION -T ~` prints `shared`). Start a shell in a
private mount namespace once, as yourself again:

```sh
sudo unshare --mount --propagation private -- \
    setpriv --reuid "$(id -u)" --regid "$(id -g)" --init-groups \
    env -i HOME="$HOME" USER="$(id -un)" PATH=/usr/bin:/bin bash
```

In that shell:

```sh
swift build -c release --product swift-mcpfs-native
mkdir -m 700 -p ~/mcp && mkdir -m 700 ~/mcp/demo
.build/release/swift-mcpfs-native check https://mcp.example.com/mcp ~/mcp/demo --resources --skills
.build/release/swift-mcpfs-native mount \
    https://mcp.example.com/mcp ~/mcp/demo --resources --skills --bearer-token-env DEMO_TOKEN
```

The mount stays in the foreground; stop it with Ctrl-C and it unmounts. In a
second shell:

```sh
ls ~/mcp/demo
.build/release/swift-mcpfs-native search ~/mcp/demo readme
.build/release/swift-mcpfs-native inspect ~/mcp/demo/<path>
```

`swift-mcpfs-native help mount` lists every option, including several
servers under one mountpoint, watched and cached resources, and template
grants. HTTPS is required except for literal loopback addresses. Tools are
listed but never executed by a broker mount.

## Documentation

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

```sh
swift test --force-resolved-versions
```

`Package.resolved` is committed; `--force-resolved-versions` fails instead of
drifting. The real-mount tests (`RealMountTests`) need a non-root user,
`/dev/fuse` and a private mount namespace; otherwise they skip and say why.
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
