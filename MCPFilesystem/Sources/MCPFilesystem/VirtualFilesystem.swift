// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Why a filesystem operation failed.
public enum FilesystemError: Error, Equatable, Sendable {
    /// The catalog, a limit or a policy value is invalid.
    case invalidCatalog
    /// Two catalog items have the same identity.
    case duplicateIdentity
    /// No entry has this path.
    case notFound
    /// The path is not a directory.
    case notDirectory
    /// The path is a directory.
    case isDirectory
    /// The handle is unknown, released or of the wrong kind.
    case invalidHandle
    /// The offset or count is out of range.
    case invalidRange
    /// A size, count or byte limit was exceeded.
    case limitExceeded
    /// The filesystem was shut down.
    case closed
    /// The entry is not a tool.
    case notTool
    /// The operation is not allowed by the mount's policy.
    case denied
}

/// The backend owns protocol validation, authentication, lifetime and transport.
/// The projection never interprets JSON or retries a tool call.
public protocol FilesystemBackend: Sendable {
    /// Reads the bytes of one admitted resource.
    func readResource(uri: String) async throws -> Data
    /// Reads the verified bytes of one skill file.
    func readSkill(uri: String) async throws -> Data
    /// Reads a resource or skill file with its cache lifetime.
    func readSnapshot(uri: String, kind: CatalogItem.Kind) async throws -> ResourceSnapshot
    /// Calls a tool once with JSON object `arguments`. Never retried.
    func callTool(name: String, arguments: Data) async throws -> ToolOutput
}

public extension FilesystemBackend {
    /// A backend without verified skill support must not fall through to a raw resource read.
    func readSkill(uri: String) async throws -> Data { throw FilesystemError.denied }
    /// Existing backends remain uncached, including the current SDK adapter.
    func readSnapshot(uri: String, kind: CatalogItem.Kind) async throws -> ResourceSnapshot {
        switch kind {
        case .resource: return ResourceSnapshot(bytes: try await readResource(uri: uri))
        case .skill: return ResourceSnapshot(bytes: try await readSkill(uri: uri))
        case .tool: throw FilesystemError.notTool
        }
    }
}

/// The result of one tool call.
public struct ToolOutput: Sendable, Equatable {
    /// The result bytes as the backend encoded them.
    public let bytes: Data
    /// Whether the tool reported an error.
    public let isError: Bool
    /// The projection a tool file returns, if the backend made one.
    public let projection: ToolProjection?
    /// Creates a tool output.
    public init(bytes: Data, isError: Bool, projection: ToolProjection? = nil) {
        self.bytes = bytes; self.isError = isError; self.projection = projection
    }
}

/// One resource, tool or skill file that a mount offers.
public struct CatalogItem: Sendable {
    /// What the item is.
    public enum Kind: String, Sendable, Hashable {
        /// An MCP resource.
        case resource
        /// An MCP tool.
        case tool
        /// A file of an MCP skill.
        case skill
    }
    /// What the item is.
    public let kind: Kind
    /// The server's exact key: resource URI, tool name or skill file URI.
    public let key: String
    /// Display metadata for a tool, not executable code. Resources ignore metadata.
    public let metadata: Data
    /// The server's display name, if any.
    public let displayName: String?
    /// The server's description, if any.
    public let summary: String?
    /// Creates a catalog item.
    public init(kind: Kind, key: String, metadata: Data = Data(), displayName: String? = nil, summary: String? = nil) {
        self.kind = kind; self.key = key; self.metadata = metadata
        self.displayName = displayName; self.summary = summary
    }
}

/// One server's catalog and the backend that serves it.
public struct Mount: Sendable {
    /// The mount name; the top-level directory in hierarchical layouts.
    public let name: String
    /// The backend that reads resources and calls tools.
    public let backend: any FilesystemBackend
    /// The frozen catalog.
    public let items: [CatalogItem]
    /// Host-owned allowlist of exact UTF-8 tool names. Empty means deny all.
    public let allowedTools: Set<Data>
    /// Creates a mount.
    public init(name: String, backend: any FilesystemBackend, items: [CatalogItem],
                allowedTools: Set<Data> = []) {
        self.name = name; self.backend = backend; self.items = items; self.allowedTools = allowedTools
    }
}

/// Resource limits of a ``VirtualFilesystem``. Every value must be positive.
public struct FilesystemLimits: Sendable {
    /// The most catalog entries across all mounts.
    public let catalogEntries: Int
    /// The most catalog metadata bytes across all mounts.
    public let catalogBytes: Int
    /// The most open handles at once.
    public let openHandles: Int
    /// The largest file, in bytes.
    public let fileBytes: Int
    /// The most bytes held by all open snapshots together.
    public let snapshotBytes: Int
    /// The most tool calls in flight at once.
    public let concurrentCalls: Int
    /// The largest tool result, in bytes.
    public let toolBytes: Int
    /// The most bytes held by all tool invocations together.
    public let invocationBytes: Int
    /// Creates limits; the defaults suit one interactive user.
    public init(catalogEntries: Int = 4096, catalogBytes: Int = 4_194_304, openHandles: Int = 64,
                fileBytes: Int = 1_048_576, snapshotBytes: Int = 16_777_216,
                concurrentCalls: Int = 4, toolBytes: Int = 1_048_576, invocationBytes: Int = 16_777_216) {
        self.catalogEntries = catalogEntries; self.catalogBytes = catalogBytes; self.openHandles = openHandles
        self.fileBytes = fileBytes; self.snapshotBytes = snapshotBytes
        self.concurrentCalls = concurrentCalls; self.toolBytes = toolBytes; self.invocationBytes = invocationBytes
    }
}

/// One path of the filesystem.
public struct Entry: Sendable, Equatable {
    /// What the path is.
    public enum Kind: Sendable { case directory, resource, tool, skill }
    /// The absolute path.
    public let path: String
    /// What the path is.
    public let kind: Kind
    /// Exact remote identity; path aliases are NOT remote URIs or tool names.
    public let remoteKey: String?
}

/// Host adapter identity for a frozen namespace. The original mount, kind and
/// exact remote key, not the projected path, identify a file across aliases.
public struct EntryDescriptor: Sendable {
    /// The entry.
    public let entry: Entry
    /// The mount the entry comes from; `nil` for shared directories.
    public let originMount: String?
    /// Whether the tool may be invoked through this entry.
    public let invocationAllowed: Bool
    /// Known without fetching. Resource/skill sizes are unknown until open.
    public let knownSize: Int?
    /// Frozen catalog metadata; retrieving it never opens or invokes the entry.
    /// The server's display name, if any.
    public let displayName: String?
    /// The server's description, if any.
    public let summary: String?
    /// The tool's metadata (its JSON definition), for tools.
    public let toolMetadata: Data?
    /// The namespace layout of the filesystem.
    public let layout: NamespaceLayout
}

/// An open file of one ``VirtualFilesystem``.
public struct FileHandle: Hashable, Sendable {
    fileprivate let owner: UUID
    fileprivate let sequence: UInt64
}

/// A frozen catalog with lazy resource reads and immutable per-open snapshots.
/// This is an in-process VFS, not a POSIX mount; the Linux products put it
/// behind FUSE.
public actor VirtualFilesystem {
    private struct Node: Sendable {
        let entry: Entry
        let backend: (any FilesystemBackend)?
        let metadata: Data
        let invocationAllowed: Bool
        let displayName: String?, summary: String?
        let originMount: String?
    }
    private let nodes: [String: Node]
    private let children: [String: [Entry]]
    private let limits: FilesystemLimits
    private let layout: NamespaceLayout
    private let mountNames: Set<String>
    private let owner = UUID()
    private var next: UInt64 = 0
    private var handles: [FileHandle: Data] = [:]
    private var pending = 0
    private var chargedBytes = 0
    private var calls = 0
    private var stopped = false
    private var resourceCache: SnapshotCache?
    private enum InvocationState {
        case input(Data), running, output(Data, Int), done
    }
    private var invocationPaths: [FileHandle: String] = [:]
    private var invocations: [FileHandle: InvocationState] = [:]
    private var invocationRetained = 0

    /// Builds the frozen namespace from all mounts. No backend is called.
    ///
    /// - Parameters:
    ///   - mounts: The mounts, each with its frozen catalog.
    ///   - limits: Resource limits.
    ///   - layout: How paths are arranged.
    ///   - cache: Opt-in snapshot caching; `nil` disables it.
    ///   - hashing: The hash used to shorten long or colliding names.
    /// - Throws: ``FilesystemError`` for an invalid catalog or limits.
    public init(mounts: [Mount], limits: FilesystemLimits = .init(), layout: NamespaceLayout = .flat,
                cache: FilesystemCachePolicy? = nil, hashing: NamespaceHashing? = nil) throws {
        guard limits.catalogEntries > 0, limits.catalogBytes > 0, limits.openHandles > 0,
              limits.fileBytes > 0, limits.snapshotBytes >= limits.fileBytes,
              limits.concurrentCalls > 0, limits.toolBytes > 0, limits.invocationBytes > 0 else { throw FilesystemError.invalidCatalog }
        var nodes: [String: Node] = [:], children: [String: [Entry]] = [:]
        var bytes = 0
        func add(_ path: String, _ parent: String?, _ kind: Entry.Kind, _ key: String? = nil,
                 _ backend: (any FilesystemBackend)? = nil, _ metadata: Data = Data(),
                 _ allowed: Bool = false, _ displayName: String? = nil, _ summary: String? = nil,
                 _ originMount: String? = nil) throws {
            guard nodes[path] == nil else { throw FilesystemError.duplicateIdentity }
            guard nodes.count < limits.catalogEntries else { throw FilesystemError.limitExceeded }
            for size in [path.utf8.count, key?.utf8.count ?? 0, metadata.count,
                         displayName?.utf8.count ?? 0, summary?.utf8.count ?? 0] {
                guard size <= limits.catalogBytes - bytes else { throw FilesystemError.limitExceeded }
                bytes += size
            }
            let entry = Entry(path: path, kind: kind, remoteKey: key)
            nodes[path] = Node(entry: entry, backend: backend, metadata: metadata, invocationAllowed: allowed,
                               displayName: displayName, summary: summary, originMount: originMount)
            if kind == .directory { children[path] = [] }
            if let parent { children[parent, default: []].append(entry) }
        }
        try add("/", nil, .directory)
        for mount in mounts {
            let name = Array(mount.name.utf8)
            guard (1...64).contains(name.count), name.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else {
                throw FilesystemError.invalidCatalog
            }
            let root = layout == .merged ? MergedNamespace.root(mount.name) : "/" + mount.name
            try add(root, "/", .directory)
            guard mount.items.count <= limits.catalogEntries - nodes.count else { throw FilesystemError.limitExceeded }
            if layout != .flat {
                let plan = try NamespaceProjection.plan(mount.items, maximumNodes: limits.catalogEntries - nodes.count,
                                                        maximumBytes: limits.catalogBytes - bytes, hashing: hashing)
                func parent(_ path: String) -> String { String(path[..<path.lastIndex(of: "/")!]) }
                for relative in plan.directories {
                    let path = root + relative
                    try add(path, parent(path), .directory)
                }
                for file in plan.files {
                    let item = mount.items[file.item], path = root + file.path
                    let kind: Entry.Kind = switch item.kind { case .resource: .resource; case .tool: .tool; case .skill: .skill }
                    try add(path, parent(path), kind, item.key, mount.backend,
                            kind == .tool ? item.metadata : Data(), kind == .tool && mount.allowedTools.contains(Data(item.key.utf8)),
                            item.displayName, item.summary, mount.name)
                }
                continue
            }
            for (kind, folder, prefix) in [(CatalogItem.Kind.resource, "resources", "r"), (.tool, "tools", "t"), (.skill, "skills", "s")] {
                let directory = root + "/" + folder
                try add(directory, root, .directory)
                let items = mount.items.filter { $0.kind == kind }.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
                var previous: Data?
                for (index, item) in items.enumerated() {
                    let identity = Data(item.key.utf8)
                    guard !identity.isEmpty else { throw FilesystemError.invalidCatalog }
                    guard identity != previous else { throw FilesystemError.duplicateIdentity }
                    previous = identity
                    // Bounded ASCII aliases, independent of Unicode normalization and path traversal.
                    let slug = String(decoding: identity.prefix(48).map { b in
                        (97...122).contains(b) || (48...57).contains(b) ? b : (65...90).contains(b) ? b + 32 : 45
                    }, as: UTF8.self)
                    let path = directory + "/" + prefix + "-" + String(index) + "-" + slug
                    let entryKind: Entry.Kind = switch kind { case .resource: .resource; case .tool: .tool; case .skill: .skill }
                    try add(path, directory, entryKind, item.key, mount.backend,
                            kind == .tool ? item.metadata : Data(), kind == .tool && mount.allowedTools.contains(identity),
                            item.displayName, item.summary, mount.name)
                }
            }
        }
        if layout == .merged {
            let namedChildren = children
            try MergedNamespace.project(labels: mounts.map(\.name), children: namedChildren, hashing: hashing) { path, source in
                let parent = String(path[..<path.lastIndex(of: "/")!])
                if let source {
                    guard let node = nodes[source.path], let origin = node.originMount else { throw FilesystemError.invalidCatalog }
                    try add(path, parent.isEmpty ? "/" : parent, source.kind, source.remoteKey, node.backend,
                            node.metadata, node.invocationAllowed, node.displayName, node.summary, origin)
                } else { try add(path, parent.isEmpty ? "/" : parent, .directory) }
            }
        }
        self.nodes = nodes; self.children = children.mapValues { $0.sorted { $0.path < $1.path } }; self.limits = limits
        self.layout = layout; self.mountNames = Set(mounts.map(\.name))
        self.resourceCache = cache.map { SnapshotCache(policy: $0) }
    }

    private func live() throws { if stopped { throw FilesystemError.closed } }
    private func node(_ path: String) throws -> Node {
        try live()
        guard path.utf8.allSatisfy({ $0 < 128 }), let node = nodes[path] else { throw FilesystemError.notFound }
        return node
    }
    /// Returns the entry at `path`.
    public func lookup(_ path: String) throws -> Entry { try node(path).entry }
    /// Returns the entry at `path` with its frozen metadata. Never calls the backend.
    public func describe(_ path: String) throws -> EntryDescriptor {
        let n = try node(path)
        return .init(entry: n.entry, originMount: n.originMount,
                     invocationAllowed: n.invocationAllowed,
                     knownSize: n.entry.kind == .tool ? n.metadata.count : nil,
                     displayName: n.displayName, summary: n.summary,
                     toolMetadata: n.entry.kind == .tool ? n.metadata : nil,
                     layout: layout)
    }

    /// Size of the immutable open snapshot, without copying its bytes.
    public func snapshotSize(_ handle: FileHandle) throws -> Int {
        try live()
        guard let data = handles[handle] else { throw FilesystemError.invalidHandle }
        return data.count
    }
    /// Lists the directory at `path`.
    public func list(_ path: String) throws -> [Entry] {
        guard try node(path).entry.kind == .directory else { throw FilesystemError.notDirectory }
        return children[path] ?? []
    }

    /// Local catalog search only; no backend work or automatic tool invocation.
    /// Skills resolve to their SKILL.md projections, not the resource aliases.
    public func search(_ query: String, kinds: Set<CatalogItem.Kind> = [.resource, .tool, .skill]) throws -> [Entry] {
        try live()
        guard query.utf8.count <= 4096 else { throw FilesystemError.limitExceeded }
        var matches: [Entry] = []
        for node in nodes.values {
            try Task.checkCancellation()
            let parts = node.entry.path.split(separator: "/")
            if layout == .merged && !["resources", "tools", "skills"].contains(parts.first.map(String.init) ?? "") { continue }
            let kind: CatalogItem.Kind
            switch node.entry.kind {
            case .directory: continue
            case .resource: kind = .resource
            case .tool: kind = .tool
            case .skill:
                kind = .skill
                guard (layout == .merged ? parts.first : parts.dropFirst().first) == "skills",
                      let key = node.entry.remoteKey, key.utf8.suffix(9).elementsEqual("/SKILL.md".utf8) else { continue }
            }
            guard kinds.contains(kind) else { continue }
            let fields = [node.displayName ?? node.entry.remoteKey ?? "", node.summary ?? ""]
            if query.isEmpty || fields.contains(where: { $0.range(of: query, options: [.caseInsensitive, .literal]) != nil }) {
                matches.append(node.entry)
            }
        }
        return matches.sorted { $0.path < $1.path }
    }

    /// Opens a file. A resource or skill file is read once, from the cache or
    /// the backend; every read of the handle sees that snapshot. A tool file
    /// opens its metadata, or an invocation when the tool may be invoked.
    public func open(_ path: String) async throws -> FileHandle {
        let node = try node(path)
        guard node.entry.kind != .directory else { throw FilesystemError.isDirectory }
        guard handles.count < limits.openHandles - pending,
              limits.fileBytes <= limits.snapshotBytes - chargedBytes, next < UInt64.max else {
            throw FilesystemError.limitExceeded
        }
        try Task.checkCancellation()
        next += 1
        let handle = FileHandle(owner: owner, sequence: next)
        pending += 1; chargedBytes += limits.fileBytes
        var reservation = limits.fileBytes
        defer { pending -= 1; chargedBytes -= reservation }
        let bytes: Data
        if node.entry.kind == .resource || node.entry.kind == .skill {
            guard let backend = node.backend, let key = node.entry.remoteKey else { throw FilesystemError.invalidCatalog }
            let kind: CatalogItem.Kind = node.entry.kind == .skill ? .skill : .resource
            guard let mount = node.originMount else { throw FilesystemError.invalidCatalog }
            let cacheKey = SnapshotCache.Key(mount: mount, kind: kind, uri: Data(key.utf8))
            if let cached = resourceCache?.lookup(cacheKey, now: .now) { bytes = cached }
            else {
                let ticket = resourceCache?.begin(cacheKey)
                defer { if let ticket { resourceCache?.abandon(cacheKey, ticket: ticket) } }
                let result = try await backend.readSnapshot(uri: key, kind: kind)
                try Task.checkCancellation(); try live()
                guard result.bytes.count <= limits.fileBytes else { throw FilesystemError.limitExceeded }
                bytes = result.bytes.withUnsafeBytes { Data($0) }
                if let ticket {
                    let now = ContinuousClock.now
                    resourceCache?.finish(cacheKey, ticket: ticket, bytes: bytes, lifetime: result.remainingLifetime(at: now), now: now)
                }
            }
        } else { bytes = node.metadata }
        try Task.checkCancellation(); try live()
        guard bytes.count <= limits.fileBytes else { throw FilesystemError.limitExceeded }
        // Force an owned value snapshot (including backends returning no-copy Data).
        let snapshot = bytes.withUnsafeBytes { Data($0) }
        handles[handle] = snapshot
        if node.entry.kind == .tool && node.invocationAllowed {
            invocationPaths[handle] = path
            invocations[handle] = .input(Data())
        }
        chargedBytes -= limits.fileBytes - snapshot.count
        reservation = 0
        return handle
    }

    /// Reads up to `count` bytes at `offset` from an open handle.
    public func read(_ handle: FileHandle, offset: Int, count: Int) throws -> Data {
        try live()
        guard let data = handles[handle] else { throw FilesystemError.invalidHandle }
        guard offset >= 0, count >= 0 else { throw FilesystemError.invalidRange }
        let start = min(offset, data.count), length = min(count, data.count - start)
        return data.subdata(in: start..<(start + length))
    }

    /// Releases an open handle.
    public func release(_ handle: FileHandle) throws {
        try live()
        guard let data = handles.removeValue(forKey: handle) else { throw FilesystemError.invalidHandle }
        chargedBytes -= data.count
        retireInvocation(handle)
    }

    private func retireInvocation(_ handle: FileHandle) {
        invocationPaths.removeValue(forKey: handle)
        switch invocations.removeValue(forKey: handle) {
        case .input(let bytes), .output(let bytes, _): invocationRetained -= bytes.count
        default: break // running call owns its input reservation until return
        }
    }

    /// Only explicitly allowed tool handles can stage invocation bytes.
    public func appendInvocation(_ handle: FileHandle, frame: Data) throws {
        try live()
        guard let state = invocations[handle] else { throw FilesystemError.invalidHandle }
        guard case .input(var bytes) = state else { throw InvocationError.alreadyStarted }
        let chunk = try InvocationFrame.decode(frame)
        guard chunk.count <= limits.toolBytes - bytes.count,
              chunk.count <= limits.invocationBytes - invocationRetained else { throw FilesystemError.limitExceeded }
        bytes.append(chunk); invocationRetained += chunk.count; invocations[handle] = .input(bytes)
    }

    /// Seals a handle before suspension. Every failure after sealing is terminal;
    /// the remote action may already have occurred. No retry on this handle.
    public func runInvocation(_ handle: FileHandle) async throws -> ToolProjection.Status {
        try live()
        guard let state = invocations[handle], let path = invocationPaths[handle] else { throw FilesystemError.invalidHandle }
        guard case .input(let input) = state else { throw InvocationError.alreadyStarted }
        try Task.checkCancellation()
        invocations[handle] = .running
        defer { invocationRetained -= input.count }
        do {
            let output = try await invoke(path, arguments: input)
            try live()
            guard case .running? = invocations[handle] else { throw FilesystemError.invalidHandle }
            guard let selected = output.projection else { throw InvocationError.missingProjection }
            guard selected.bytes.count <= limits.invocationBytes - invocationRetained else { throw FilesystemError.limitExceeded }
            invocationRetained += selected.bytes.count
            invocations[handle] = .output(selected.bytes, 0)
            return selected.status
        } catch {
            if case .running? = invocations[handle] { invocations[handle] = .done }
            throw error
        }
    }

    /// Returns the next result frame of a finished invocation; an empty
    /// payload marks the end.
    public func nextInvocationFrame(_ handle: FileHandle) throws -> Data {
        try live()
        guard let state = invocations[handle] else { throw FilesystemError.invalidHandle }
        switch state {
        case .input, .running: throw InvocationError.notReady
        case .done: return try InvocationFrame.encode(Data())
        case .output(let bytes, let offset):
            let count = min(InvocationFrame.payloadCapacity, bytes.count - offset)
            let frame = try InvocationFrame.encode(bytes.subdata(in: offset..<(offset + count)))
            if offset + count == bytes.count {
                invocationRetained -= bytes.count; invocations[handle] = .done
            } else { invocations[handle] = .output(bytes, offset + count) }
            return frame
        }
    }

    /// Host notification/lifecycle hook. Existing handles keep their snapshots.
    /// The host must retire the entire VFS on an authorization-context change.
    public func invalidate(mount: String, uri: String? = nil) throws {
        try live()
        guard mountNames.contains(mount) else {
            throw FilesystemError.notFound
        }
        resourceCache?.invalidate(mount: mount, uri: uri.map { Data($0.utf8) })
    }

    /// Explicit dispatch only. A cancelled/lost response does not imply remote rollback.
    public func invoke(_ path: String, arguments: Data) async throws -> ToolOutput {
        let node = try node(path)
        guard node.entry.kind == .tool else { throw FilesystemError.notTool }
        guard node.invocationAllowed else { throw FilesystemError.denied }
        guard calls < limits.concurrentCalls, arguments.count <= limits.toolBytes else { throw FilesystemError.limitExceeded }
        guard let backend = node.backend, let key = node.entry.remoteKey else { throw FilesystemError.invalidCatalog }
        try Task.checkCancellation()
        let input = arguments.withUnsafeBytes { Data($0) }
        guard let mount = node.originMount else { throw FilesystemError.invalidCatalog }
        resourceCache?.invalidate(mount: mount)
        calls += 1
        defer { calls -= 1; resourceCache?.invalidate(mount: mount) }
        let output = try await backend.callTool(name: key, arguments: input)
        try Task.checkCancellation(); try live()
        guard output.bytes.count <= limits.toolBytes else { throw FilesystemError.limitExceeded }
        let projection: ToolProjection?
        if let selected = output.projection {
            guard selected.bytes.count <= limits.toolBytes else { throw FilesystemError.limitExceeded }
            guard (selected.status == .error) == output.isError else { throw FilesystemError.invalidCatalog }
            projection = .init(bytes: selected.bytes.withUnsafeBytes { Data($0) }, status: selected.status)
        } else { projection = nil }
        return ToolOutput(bytes: output.bytes.withUnsafeBytes { Data($0) }, isError: output.isError, projection: projection)
    }

    /// Reject new work and retire handles. In-flight backend calls are not joined here.
    public func shutdown() {
        stopped = true
        resourceCache = nil
        for handle in Array(invocations.keys) { retireInvocation(handle) }
        for data in handles.values { chargedBytes -= data.count }
        handles.removeAll()
    }
}
