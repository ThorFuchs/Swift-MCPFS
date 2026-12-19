// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import CLinuxMCPFS
import MCPFilesystem

/// Positive errno at the low-level adapter boundary. The eventual FUSE driver
/// owns request correlation and conversion to negative kernel reply errors.
public struct LinuxFailure: Error, Equatable, Sendable {
    /// The positive `errno` value.
    public let errno: Int32
    /// Creates a failure with a positive `errno` value.
    public init(_ errno: Int32) { self.errno = errno }
    static func translate(_ error: any Error) -> Self {
        if let failure = error as? Self { return failure }
        if error is CancellationError { return .init(EINTR) }
        if let failure = error as? FilesystemError {
            switch failure {
            case .notFound: return .init(ENOENT)
            case .notDirectory: return .init(ENOTDIR)
            case .isDirectory: return .init(EISDIR)
            case .invalidHandle: return .init(EBADF)
            case .invalidRange, .invalidCatalog, .duplicateIdentity: return .init(EINVAL)
            case .limitExceeded: return .init(ENOSPC)
            case .closed: return .init(ENODEV)
            case .notTool: return .init(ENOTTY)
            case .denied: return .init(EACCES)
            }
        }
        if let failure = error as? InvocationError {
            switch failure {
            case .invalidFrame: return .init(EINVAL)
            case .alreadyStarted: return .init(EALREADY)
            case .notReady: return .init(EAGAIN)
            case .missingProjection: return .init(EIO)
            }
        }
        return .init(EIO)
    }
}

/// The `stat` attributes of one node of a ``LinuxFilesystemView``.
public struct LinuxAttributes: Equatable, Sendable {
    /// The node's inode number. ``LinuxFilesystemView/root`` is the root.
    public let inode: UInt64
    /// The size in bytes; `0` while ``sizeKnown`` is false.
    public let size: UInt64
    /// The file type and permission bits. Everything is read-only for the owner.
    public let mode: UInt32
    /// The number of hard links.
    public let links: UInt32
    /// The owning user ID.
    public let uid: UInt32
    /// The owning group ID.
    public let gid: UInt32
    /// False until a resource has been opened. A zero size can also be known.
    public let sizeKnown: Bool
}

/// The ioctl command numbers of a tool file. A client appends argument
/// frames, runs the tool once, then reads result frames.
public enum LinuxIOCTL {
    /// Appends one frame of JSON arguments.
    public static let append = mcpfs_append_command()
    /// Runs the tool with the appended arguments. At most once per open file.
    public static let run = mcpfs_run_command()
    /// Reads the next result frame.
    public static let next = mcpfs_next_command()
}

/// The reply to one tool-file ioctl.
public struct LinuxIOCTLReply: Equatable, Sendable {
    /// The ioctl's return value.
    public let result: Int32
    /// The output frame: empty, or exactly 4096 bytes for ``LinuxIOCTL/next``.
    public let output: Data
}

/// Linux FUSE operation semantics, not a mounted FUSE session. One exclusively
/// owned VFS per view; kernel handle numbers are local to that view/session.
/// The tree is frozen. Every alias of one file shares its inode, but directories
/// have their own parents. No backend requests during catalog construction.
public actor LinuxFilesystemView {
    /// The inode number of the root directory.
    public static let root: UInt64 = 1
    private struct Identity: Hashable {
        let mount: String, kind: String, key: Data
    }
    private struct Node: Sendable {
        let descriptor: EntryDescriptor
        let parent: UInt64
        var links: UInt32
        var children: [String: UInt64] = [:]
    }
    private enum Handle: Sendable {
        case file(inode: UInt64, handle: MCPFilesystem.FileHandle, size: Int)
        case directory(inode: UInt64)
    }
    private let vfs: VirtualFilesystem
    private let nodes: [UInt64: Node]
    private let toolScripts: ToolScriptProjection?
    private let uid: UInt32, gid: UInt32, maximumHandles: Int, maximumTransfer: Int
    private var handles: [UInt64: Handle] = [:]
    private var pending = 0, next: UInt64 = 0
    private var observed: [UInt64: (sequence: UInt64, size: Int)] = [:]
    private var closed = false

    private init(vfs: VirtualFilesystem, nodes: [UInt64: Node], uid: UInt32, gid: UInt32,
                 maximumHandles: Int, maximumTransfer: Int, toolScripts: ToolScriptProjection?) {
        self.vfs = vfs; self.nodes = nodes; self.uid = uid; self.gid = gid
        self.maximumHandles = maximumHandles; self.maximumTransfer = maximumTransfer
        self.toolScripts = toolScripts
    }

    /// Bound both path records (including aliases) and logical retained strings.
    /// A failed construction does not take ownership of or shut down the VFS.
    public static func create(vfs: VirtualFilesystem, uid: UInt32, gid: UInt32,
                              maximumEntries: Int = 4096, maximumCatalogBytes: Int = 4_194_304,
                              maximumHandles: Int = 64, maximumTransfer: Int = 1_048_576,
                              toolScripts: ToolScriptProjection? = nil) async throws -> Self {
        do {
            guard (1...262_144).contains(maximumEntries), maximumCatalogBytes > 0,
                  (1...4096).contains(maximumHandles), (4096...1_048_576).contains(maximumTransfer) else { throw LinuxFailure(EINVAL) }
            var nodes: [UInt64: Node] = [:], files: [Identity: UInt64] = [:]
            var bytes = 0, entries = 0, next: UInt64 = 1
            var queue: [(path: String, parent: UInt64)] = [("/", 1)]
            // Charge queue growth before retaining a path. Catalog is immutable.
            entries = 1; bytes = 1
            if let script = toolScripts?.bytes {
                guard script.count <= maximumCatalogBytes - bytes else { throw LinuxFailure(ENOSPC) }
                bytes += script.count
            }
            while !queue.isEmpty {
                try Task.checkCancellation()
                let (path, parent) = queue.removeLast()
                let d = try await vfs.describe(path)
                let name = path == "/" ? "" : String(path.split(separator: "/").last!)
                let ino: UInt64
                if d.entry.kind == .directory {
                    ino = next; next += 1
                    nodes[ino] = .init(descriptor: d, parent: parent, links: 2)
                    let children = try await vfs.list(path)
                    for entry in children.reversed() {
                        guard entries < maximumEntries, entry.path.utf8.count <= maximumCatalogBytes - bytes else { throw LinuxFailure(ENOSPC) }
                        entries += 1; bytes += entry.path.utf8.count
                        queue.append((entry.path, ino))
                    }
                } else {
                    guard let mount = d.originMount, let key = d.entry.remoteKey else { throw LinuxFailure(EIO) }
                    let kind = String(describing: d.entry.kind)
                    let identity = Identity(mount: mount, kind: kind, key: Data(key.utf8))
                    if let existing = files[identity] {
                        ino = existing
                        guard nodes[ino]?.descriptor.invocationAllowed == d.invocationAllowed,
                              nodes[ino]?.descriptor.knownSize == d.knownSize else { throw LinuxFailure(EIO) }
                        nodes[ino]!.links += 1
                    } else {
                        for n in [mount.utf8.count, key.utf8.count, kind.utf8.count,
                                  d.displayName?.utf8.count ?? 0, d.summary?.utf8.count ?? 0,
                                  d.toolMetadata?.count ?? 0] {
                            guard n <= maximumCatalogBytes - bytes else { throw LinuxFailure(ENOSPC) }
                            bytes += n
                        }
                        ino = next; next += 1; files[identity] = ino
                        nodes[ino] = .init(descriptor: d, parent: parent, links: 1)
                    }
                }
                if path != "/" {
                    guard name.utf8.count <= 255, !name.isEmpty, nodes[parent]?.children[name] == nil else { throw LinuxFailure(EIO) }
                    nodes[parent]!.children[name] = ino
                    if d.entry.kind == .directory { nodes[parent]!.links += 1 }
                }
            }
            try Task.checkCancellation()
            return Self(vfs: vfs, nodes: nodes, uid: uid, gid: gid,
                        maximumHandles: maximumHandles, maximumTransfer: maximumTransfer, toolScripts: toolScripts)
        } catch { throw LinuxFailure.translate(error) }
    }

    private func live() throws { if closed { throw LinuxFailure(ENODEV) } }
    private func node(_ ino: UInt64) throws -> Node {
        try live(); guard let n = nodes[ino] else { throw LinuxFailure(ENOENT) }; return n
    }
    private func directory(_ ino: UInt64) throws -> Node {
        let n = try node(ino); guard n.descriptor.entry.kind == .directory else { throw LinuxFailure(ENOTDIR) }; return n
    }
    private func file(_ ino: UInt64, _ fh: UInt64) throws -> (MCPFilesystem.FileHandle, Int) {
        try live()
        guard case .file(let bound, let handle, let size)? = handles[fh], bound == ino else { throw LinuxFailure(EBADF) }
        return (handle, size)
    }
    private func reserve() throws -> UInt64 {
        try live()
        guard handles.count < maximumHandles - pending, next < UInt64.max else { throw LinuxFailure(EMFILE) }
        next += 1; return next
    }
    /// Returns the inode of `name` in the directory `parent`.
    /// - Throws: ``LinuxFailure`` with `ENOENT` or `ENOTDIR`.
    public func lookup(parent: UInt64, name: String) throws -> UInt64 {
        let n = try directory(parent)
        if name == "." { return parent }; if name == ".." { return n.parent }
        guard name.utf8.allSatisfy({ $0 < 128 }), let ino = n.children[name] else { throw LinuxFailure(ENOENT) }
        return ino
    }
    private func script(_ n: Node) -> Data? {
        n.descriptor.entry.kind == .tool && n.descriptor.invocationAllowed ? toolScripts?.bytes : nil
    }
    /// Read-only metadata from the frozen catalog. No backend work and no file
    /// open. The `user.mcp.*` attributes are this library's own interface, not a
    /// claim of reference ABI compatibility. Oversized xattrs fail explicitly.
    public func extendedAttributeNames(_ ino: UInt64) throws -> [String] {
        let n = try node(ino)
        if ino == Self.root { return ["user.mcp.catalog_version", "user.mcp.layout"] }
        guard n.descriptor.entry.kind != .directory else { return [] }
        var names = ["user.mcp.kind", "user.mcp.origin"]
        if n.descriptor.displayName != nil { names.append("user.mcp.display_name") }
        if n.descriptor.summary != nil { names.append("user.mcp.description") }
        switch n.descriptor.entry.kind {
        case .directory: break
        case .tool:
            names += ["user.mcp.name", "user.mcp.tool_metadata", "user.mcp.tool_metadata_size"]
            if script(n) != nil { names.append("user.mcp.mime_type") }
        case .resource, .skill: names.append("user.mcp.uri")
        }
        return names.sorted()
    }
    /// Returns the value of one `user.mcp.*` extended attribute (at most 64 KiB).
    /// - Throws: ``LinuxFailure`` with `ENODATA` when the node has no such attribute.
    public func extendedAttribute(_ ino: UInt64, name: String) throws -> Data {
        let n = try node(ino)
        guard try extendedAttributeNames(ino).contains(name) else { throw LinuxFailure(ENODATA) }
        let bytes: Data
        switch name {
        case "user.mcp.catalog_version": bytes = Data("1".utf8)
        case "user.mcp.layout": bytes = Data(String(describing: n.descriptor.layout).utf8)
        case "user.mcp.kind": bytes = Data(String(describing: n.descriptor.entry.kind).utf8)
        case "user.mcp.origin":
            guard let origin = n.descriptor.originMount else { throw LinuxFailure(EIO) }
            bytes = Data(origin.utf8)
        case "user.mcp.display_name": bytes = Data((n.descriptor.displayName ?? "").utf8)
        case "user.mcp.description": bytes = Data((n.descriptor.summary ?? "").utf8)
        case "user.mcp.tool_metadata":
            guard let metadata = n.descriptor.toolMetadata else { throw LinuxFailure(EIO) }
            bytes = metadata
        case "user.mcp.tool_metadata_size":
            guard let metadata = n.descriptor.toolMetadata else { throw LinuxFailure(EIO) }
            bytes = Data(String(metadata.count).utf8)
        case "user.mcp.mime_type": bytes = Data("text/x-shellscript".utf8)
        default:
            guard let key = n.descriptor.entry.remoteKey else { throw LinuxFailure(EIO) }
            bytes = Data(key.utf8)
        }
        guard bytes.count <= 65_536 else { throw LinuxFailure(E2BIG) }
        return bytes
    }
    /// Returns the attributes of a node. With an open `handle`, the size is the
    /// size of that handle's snapshot.
    public func attributes(_ ino: UInt64, handle: UInt64? = nil) throws -> LinuxAttributes {
        let n = try node(ino), dir = n.descriptor.entry.kind == .directory
        let projected = script(n)
        var size = dir ? 0 : projected?.count ?? observed[ino]?.size ?? n.descriptor.knownSize
        if let handle {
            if dir {
                guard case .directory(let bound)? = handles[handle], bound == ino else { throw LinuxFailure(EBADF) }
            } else { size = try file(ino, handle).1 }
        }
        return .init(inode: ino, size: UInt64(size ?? 0), mode: dir ? 0o40500 : projected == nil ? 0o100400 : 0o100500,
                     links: n.links, uid: uid, gid: gid, sizeKnown: size != nil)
    }
    /// Opens a directory and returns a handle for listing it.
    public func openDirectory(_ ino: UInt64) throws -> UInt64 {
        _ = try directory(ino); let fh = try reserve(); handles[fh] = .directory(inode: ino); return fh
    }
    /// Native struct fuse_dirent records, with opaque continuation cookies. Never
    /// split a record; a too-small buffer returns EINVAL instead of false EOF.
    public func readDirectory(_ ino: UInt64, handle: UInt64, offset: UInt64, maximumBytes: Int) throws -> Data {
        let n = try directory(ino)
        guard case .directory(let bound)? = handles[handle], bound == ino else { throw LinuxFailure(EBADF) }
        guard maximumBytes >= 0, maximumBytes <= maximumTransfer else { throw LinuxFailure(EINVAL) }
        let names = [".", ".."] + n.children.keys.sorted()
        guard offset <= UInt64(names.count) else { throw LinuxFailure(EINVAL) }
        var result = Data()
        for i in Int(offset)..<names.count {
            let name = names[i], bytes = Array(name.utf8)
            let child = i == 0 ? ino : i == 1 ? n.parent : n.children[name]!
            let type = nodes[child]!.descriptor.entry.kind == .directory ? mcpfs_dir_type() : mcpfs_file_type()
            let size = mcpfs_dirent_size(bytes.count)
            guard size > 0 else { throw LinuxFailure(EIO) }
            if size > maximumBytes - result.count {
                if result.isEmpty { throw LinuxFailure(EINVAL) }; break
            }
            var record = Data(count: size)
            let status = record.withUnsafeMutableBytes { out in
                bytes.withUnsafeBufferPointer { source in
                    mcpfs_encode_dirent(out.bindMemory(to: UInt8.self).baseAddress, size, child,
                                        UInt64(i + 1), type, source.baseAddress, bytes.count)
                }
            }
            guard status == 0 else { throw LinuxFailure(status) }; result.append(record)
        }
        return result
    }
    /// Releases a handle from ``openDirectory(_:)``.
    public func releaseDirectory(_ ino: UInt64, handle: UInt64) throws {
        try live(); guard case .directory(let bound)? = handles[handle], bound == ino else { throw LinuxFailure(EBADF) }
        handles.removeValue(forKey: handle)
    }
    /// Opens a file read-only and returns a handle. Opening a resource or skill
    /// file reads one snapshot from the server; every read of the handle sees
    /// that snapshot.
    /// - Throws: ``LinuxFailure``; any write flag is refused.
    public func open(_ ino: UInt64, flags: Int32 = O_RDONLY) async throws -> UInt64 {
        do {
            let n = try node(ino)
            guard n.descriptor.entry.kind != .directory else { throw LinuxFailure(EISDIR) }
            guard mcpfs_readonly_flags(flags) != 0 else { throw LinuxFailure(EROFS) }
            try Task.checkCancellation()
            let fh = try reserve(); pending += 1; defer { pending -= 1 }
            let handle = try await vfs.open(n.descriptor.entry.path)
            do {
                let coreSize = try await vfs.snapshotSize(handle)
                let size = script(n)?.count ?? coreSize
                try Task.checkCancellation(); try live()
                handles[fh] = .file(inode: ino, handle: handle, size: size)
                if fh > (observed[ino]?.sequence ?? 0) { observed[ino] = (fh, size) }
                return fh
            } catch {
                // shutdown already retires all core handles. Otherwise release
                // this admitted handle even when cancellation won the race.
                if !closed { try await vfs.release(handle) }
                throw error
            }
        } catch { throw LinuxFailure.translate(error) }
    }
    /// Reads up to `count` bytes at `offset` from an open handle's snapshot.
    public func read(_ ino: UInt64, handle: UInt64, offset: UInt64, count: Int) async throws -> Data {
        do {
            let (h, size) = try file(ino, handle)
            guard count >= 0, count <= maximumTransfer else { throw LinuxFailure(EINVAL) }
            let start = Int(min(offset, UInt64(size)))
            if let projected = script(try node(ino)) {
                return Data(projected.dropFirst(start).prefix(count))
            }
            let bytes = try await vfs.read(h, offset: start, count: count)
            _ = try file(ino, handle); return bytes
        } catch { throw LinuxFailure.translate(error) }
    }
    /// Releases a handle from ``open(_:flags:)``.
    public func release(_ ino: UInt64, handle: UInt64) async throws {
        do {
            let (h, _) = try file(ino, handle); handles.removeValue(forKey: handle)
            try await vfs.release(h)
        } catch { throw LinuxFailure.translate(error) }
    }
    /// Restricted Linux ioctl ABI. No retry/unrestricted/compat pointer mode.
    /// Only RUN dispatches. Native reply transport is a separate FS02-B gate.
    public func ioctl(_ ino: UInt64, handle: UInt64, command: UInt32, flags: UInt32 = 0,
                      input: Data = Data(), outputSize: Int = 0) async throws -> LinuxIOCTLReply {
        do {
            let (h, _) = try file(ino, handle); let n = try node(ino)
            guard n.descriptor.entry.kind == .tool else { throw LinuxFailure(ENOTTY) }
            guard n.descriptor.invocationAllowed else { throw LinuxFailure(EACCES) }
            guard flags == 0 else { throw LinuxFailure(ENOTTY) }
            let reply: LinuxIOCTLReply
            switch command {
            case LinuxIOCTL.append:
                guard input.count == InvocationFrame.size, outputSize == 0 else { throw LinuxFailure(EINVAL) }
                try await vfs.appendInvocation(h, frame: input); reply = .init(result: 0, output: Data())
            case LinuxIOCTL.run:
                guard input.isEmpty, outputSize == 0 else { throw LinuxFailure(EINVAL) }
                let status = try await vfs.runInvocation(h); reply = .init(result: Int32(status.rawValue), output: Data())
            case LinuxIOCTL.next:
                guard input.isEmpty, outputSize == InvocationFrame.size else { throw LinuxFailure(EINVAL) }
                reply = .init(result: 0, output: try await vfs.nextInvocationFrame(h))
            default: throw LinuxFailure(ENOTTY)
            }
            _ = try file(ino, handle); return reply
        } catch { throw LinuxFailure.translate(error) }
    }
    /// Retire the exclusive VFS. In-flight noncooperative calls are not joined;
    /// the FUSE session that owns the view cancels and joins its request tasks.
    public func shutdown() async {
        if closed { return }; closed = true; handles.removeAll(); observed.removeAll()
        await vfs.shutdown()
    }
}
