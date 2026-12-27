# Changelog

## Unreleased

- A [documentation website](https://thorfuchs.github.io/Swift-MCPFS/) with an example,
  the safety rules and the API reference of every module.
- Accept every swift-mcp-extensions release below 1.0 from 0.2.1 on (was 0.2.x),
  so a new minor release of it still fits MCPFS.

## 1.0.1 (2026-12-22)

The public API is unchanged from 1.0.0. `CommandSurface.version` and
`LinuxHTTPMountRuntime.version` are `1.0.1`.

- Require swift-mcp-extensions 0.2.1 (was 0.1.x), so MCPFS works in one package
  graph with other users of 0.2. No source changes for MCPFS users. The package
  graph now also contains Swift-JSON and Swift-SQLite, which MCPFS does not use.
  MCPFS was not affected by the advisory fixed in 0.2.1 (GHSA-8r73-7fg2-p86r):
  only its tests use `MCPHummingbird`.

- Add [five runnable examples](Examples/README.md) in a separate Swift package
  using the SDK in this checkout, including a read-only macOS browser.
  Each example includes a guide with commands, expected results and source links.

- README: badges, an example tree, highlights, documentation index and related
  projects. Code of Conduct, issue and pull request templates, CODEOWNERS and
  Dependabot for GitHub Actions and Swift dependencies.

## 1.0.0 (2026-12-19)

First stable release. The API is unchanged from 1.0.0-rc.1.

- Qualified on ARM64 (aarch64): the full suite in debug and release and the
  real FUSE mount tests, on an Ubuntu 24.04 ARM64 machine and in CI.
- `CommandSurface.version` and `LinuxHTTPMountRuntime.version` are `1.0.0`.
- The real-mount tests say why they cannot run (root, no `/dev/fuse`, no
  `fusermount3`, or a shared mount propagation) instead of failing with the
  broker's `sharedParent`; CONTRIBUTING.md shows how to run them in a private
  mount namespace.
- CI runs every Linux job, including the real FUSE mount, on ARM64 (aarch64)
  as well as x86_64.
- Repository hygiene: campaign notes and qualification scripts moved to
  `Docs/History`; short module READMEs; `SECURITY.md`, `CONTRIBUTING.md` and
  `.spi.yml` added. No code changes.

## 1.0.0-rc.1 (2026-12-19)

First release candidate of Swift-MCPFS as its own package, built on the
official [Swift MCP SDK](https://github.com/modelcontextprotocol/swift-sdk) 1.0.

### Changed

- **MCPFilesystemSDK** now runs on the official `MCP.Client` (was the retired
  Swift-MCP-SDK client). `SDKFilesystemBackend.discover(name:client:policy:limits:)`
  takes a connected `MCP.Client`. Both protocol eras work: the 2025-11-25
  handshake (`resources/subscribe`) and the stateless 2026-07-28 revision
  (`subscriptions/listen`).
- **MCPFilesystemRuntime** connects with `AsyncHTTPClientTransport` from
  swift-mcp-extensions 0.1 and the official client, one owned HTTP client per
  server, no redirects and no proxy.
- One root `Package.swift` (Swift tools 6.2) builds every product; the
  per-package manifests are gone. `Package.resolved` is committed.
- Watched resources are cached only when the server sends a time to live
  (`timeToLive` on the read result), as before with `ttlMs`.

### Added

- Doc comments for every public declaration and a DocC catalog per library
  (`Scripts/docs.sh`, warnings are errors).
- `CommandSurface.version` and `LinuxHTTPMountRuntime.version` (`1.0.0-rc.1`),
  shown by `help` and sent to servers as the client version.
- End-to-end tests through the kernel (`RealMountTests`): broker mount,
  runtime over HTTP, mounted-catalog search, watched and cached resources,
  unmount. A CI job runs them as an unprivileged user.
- Tests against a real official `Server`, in memory and over HTTP on
  Hummingbird, for both protocol eras.

### Removed

- The `--experimental-native` opt-in of `swift-mcpfs-native mount` and the
  `CLIError.mountOptInRequired` case: `mount ENDPOINT MOUNTPOINT [options]`
  mounts directly. Help and diagnostics no longer use the campaign's
  internal stage names; `help` shows the version.
- The old SDK's wire-validation tests (malformed, foreign or duplicate
  subscription acknowledgements): the official client owns that validation.
- The HTTP fixture executable `MCPFSRuntimeHTTPFixture` and the
  approval-gated quiet-watch test (W02).

### Known limits

- Linux only for mounting; the library products also build on macOS and iOS.
- A broker mount never executes tools, and STDIO servers are not mounted.
