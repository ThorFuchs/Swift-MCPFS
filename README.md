# Swift-MCPFS

Mount the resources, tools and skills of [MCP](https://modelcontextprotocol.io)
servers as a filesystem, in Swift. Built on the official
[Swift MCP SDK](https://github.com/modelcontextprotocol/swift-sdk), with a Linux
FUSE front end that needs no root and no libfuse. Apache-2.0.

**Status: 1.0.0-rc.1, release candidate.** The API is what 1.0.0 is planned to
ship. 1.0.0 follows after the native operator runs on ARM64 and physical
machines.

## What you get

| Product | Platforms | What it is |
|---|---|---|
| `MCPFilesystem` | macOS, iOS, Linux | The virtual filesystem: frozen catalog, lazy reads, one snapshot per open file, opt-in caching, tool files. No dependencies. |
| `MCPFilesystemSDK` | macOS, iOS, Linux | The backend for the official `MCP.Client`: resources, template grants, tools, fixed and dynamic skills, resource watches. Both protocol eras (2025-11-25 handshake, 2026-07-28 stateless). |
| `MCPFilesystemHost` | macOS, iOS, Linux | Mount plans, the command-line grammar, HTTP admission and the mount lifecycle. |
| `MCPFilesystemLinux` | Linux | FUSE 7.31 driver on an owned `/dev/fuse` descriptor, Linux view with `user.mcp.*` extended attributes, mounted-catalog search and tool invocation. |
| `MCPFilesystemMountBroker` | Linux | One unprivileged foreground mount through the setuid `fusermount3` helper, with verified unmount. |
| `MCPFilesystemRuntime` | Linux | Mounts HTTP servers end to end: `AsyncHTTPClientTransport` from [swift-mcp-extensions](https://github.com/ThorFuchs/swift-mcp-extensions), the official client and the FUSE driver. |
| `swift-mcpfs-native` | Linux | The command line for all of the above. |
| `swift-mcpfs` | macOS, iOS, Linux | The portable command line: `check`, `doctor` (Linux) and `help`. |

Every public API is documented. Build the DocC archives with
`Scripts/docs.sh` (warnings are errors).

## Requirements

- Swift 6.2 or later (CI: 6.2.3 and 6.4.2 on Linux x86_64 and ARM64, Xcode 26 on macOS).
- For mounting on Linux: a non-root user, read/write access to `/dev/fuse` and
  the `fuse3` package (`/usr/bin/fusermount3`).

## Use it as a library

```swift
dependencies: [
    .package(url: "https://github.com/ThorFuchs/Swift-MCPFS.git", exact: "1.0.0-rc.1"),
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

## Build and test

```sh
swift test --force-resolved-versions
```

`Package.resolved` is committed; `--force-resolved-versions` fails instead of
drifting. The real-mount tests (`RealMountTests`) run only as a non-root user
with `/dev/fuse`; CI runs them in a dedicated job.

## History

The code started in `ThorFuchs/Swift-MCP-SDK` under `Experimental/` and was
imported here with its history. [Docs/History](Docs/History) keeps that
campaign's notes and qualification scripts, and
[PROVENANCE-commit-map.txt](Docs/History/PROVENANCE-commit-map.txt) maps the
old commit ids, which the R1–R3 qualification evidence cites, to the ids in
this repository.

## Contributing and security

See [CONTRIBUTING.md](CONTRIBUTING.md). Report vulnerabilities privately as
described in [SECURITY.md](SECURITY.md).

See [CHANGELOG.md](CHANGELOG.md) for what changed in this release.
