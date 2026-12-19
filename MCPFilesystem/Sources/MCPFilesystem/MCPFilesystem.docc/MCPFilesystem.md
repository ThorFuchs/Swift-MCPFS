# ``MCPFilesystem``

A read-mostly virtual filesystem over the resources, tools and skills of MCP servers.

## Overview

`MCPFilesystem` turns the catalogs of one or more MCP servers into a frozen
tree of files. Resource and skill files are read lazily, one immutable
snapshot per open handle. Tool files expose a tool's definition and, when the
host allows it, run the tool once per open handle.

The module has no dependencies and never speaks MCP itself. A
``FilesystemBackend``, such as `SDKFilesystemBackend` from `MCPFilesystemSDK`,
reads resources and calls tools; the filesystem enforces limits, names and
lifetimes.

```swift
let mount = Mount(name: "demo", backend: backend, items: catalog)
let fs = try VirtualFilesystem(mounts: [mount])
for entry in try await fs.list("/demo/resources") {
    let handle = try await fs.open(entry.path)
    let bytes = try await fs.read(handle, offset: 0, count: 4096)
    try await fs.release(handle)
}
```

Caching is off unless the host passes a ``FilesystemCachePolicy`` and the
backend gives a snapshot a lifetime, which an MCPFS backend does only for
resources under an acknowledged ``ResourceWatch``.

## Topics

### The filesystem

- ``VirtualFilesystem``
- ``Mount``
- ``CatalogItem``
- ``FilesystemBackend``
- ``FilesystemLimits``
- ``NamespaceLayout``
- ``FilesystemError``

### Resources and caching

- ``ResourceRepresentation``
- ``ResourceContentPart``
- ``ResourceFidelity``
- ``ConcreteResourceGrant``
- ``ResourceSnapshot``
- ``FilesystemCachePolicy``
- ``ResourceWatch``
- ``ResourceWatchPlan``
- ``ResourceChange``

### Tools

- ``ToolOutput``
- ``ToolProjection``
- ``InvocationFrame``
- ``InvocationError``

### Skills

- ``FixedSkillAuthority``
- ``FixedSkillFile``
- ``DynamicSkillDirectory``
- ``DynamicSkillRegistry``
- ``DynamicSkillChild``
