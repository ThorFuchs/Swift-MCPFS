// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import CLinuxMCPFS

/// One file of a mounted MCPFS catalog, as its extended attributes describe it.
public struct MountedEntry: Codable, Equatable, Sendable {
    /// What the file projects.
    public enum Kind: String, Codable, Hashable, Sendable {
        /// An MCP resource.
        case resource
        /// An MCP tool.
        case tool
        /// A file of an MCP skill.
        case skill
    }
    /// The absolute path of the file.
    public let path: String
    /// What the file projects.
    public let kind: Kind
    /// The server's own key: a resource URI, tool name or skill URI.
    public let remoteKey: String
    /// The name of the mount (server) the file comes from.
    public let origin: String
    /// The server's display name, if it gave one.
    public let displayName: String?
    /// The server's description, if it gave one.
    public let summary: String?
    /// The size of the tool's metadata attribute, for tools.
    public let toolMetadataBytes: Int?
    /// Whether the tool's metadata can be read as help text.
    public var toolHelpAvailable: Bool {
        kind == .tool && toolMetadataBytes.map { (0...MountedCatalog.maximumAttributeBytes).contains($0) } == true
    }

    enum CodingKeys: String, CodingKey {
        case path, kind, remoteKey, origin, displayName, summary, toolMetadataBytes, toolHelpAvailable
    }
    /// Encodes the entry, including ``toolHelpAvailable``.
    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(path, forKey: .path)
        try fields.encode(kind, forKey: .kind)
        try fields.encode(remoteKey, forKey: .remoteKey)
        try fields.encode(origin, forKey: .origin)
        try fields.encodeIfPresent(displayName, forKey: .displayName)
        try fields.encodeIfPresent(summary, forKey: .summary)
        try fields.encodeIfPresent(toolMetadataBytes, forKey: .toolMetadataBytes)
        try fields.encode(toolHelpAvailable, forKey: .toolHelpAvailable)
    }
    /// Decodes an entry. ``toolHelpAvailable`` is derived, not decoded.
    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        path = try fields.decode(String.self, forKey: .path)
        kind = try fields.decode(Kind.self, forKey: .kind)
        remoteKey = try fields.decode(String.self, forKey: .remoteKey)
        origin = try fields.decode(String.self, forKey: .origin)
        displayName = try fields.decodeIfPresent(String.self, forKey: .displayName)
        summary = try fields.decodeIfPresent(String.self, forKey: .summary)
        toolMetadataBytes = try fields.decodeIfPresent(Int.self, forKey: .toolMetadataBytes)
    }
    init(path: String, kind: Kind, remoteKey: String, origin: String,
         displayName: String?, summary: String?, toolMetadataBytes: Int? = nil) {
        self.path = path; self.kind = kind; self.remoteKey = remoteKey
        self.origin = origin; self.displayName = displayName; self.summary = summary
        self.toolMetadataBytes = toolMetadataBytes
    }
}

/// The result of searching a mounted catalog.
public struct MountedSearchResult: Codable, Sendable {
    /// The matching entries, sorted by path, up to the result limit.
    public let entries: [MountedEntry]
    /// Whether more entries matched than the result limit allowed.
    public let truncated: Bool
    /// How many entries were inspected.
    public let scannedEntries: Int
}

/// Why inspecting a mounted catalog failed.
public enum MountedCatalogError: Error, Equatable, Sendable {
    /// The path or query is not acceptable.
    case invalidInput
    /// The path is not on a read-only, owner-only MCPFS mount.
    case unsupportedCatalog
    /// An extended attribute is missing or malformed.
    case invalidMetadata
    /// An entry, attribute, depth or byte limit was exceeded.
    case limitExceeded
    /// A system call failed with this `errno`.
    case os(Int32)
}

/// Local metadata inspection of an owner-only, read-only MCPFS FUSE mount.
/// No file contents, tool ioctl, credential or transport operation is performed.
/// This checks an interface, ownership/mode and read-only FUSE identity, not
/// remote server trust or the broker's full mount-option admission.
/// The same-UID/root/host trust boundary of the foreground broker still applies.
public enum MountedCatalog {
    /// The most entries one listing or search inspects.
    public static let maximumEntries = 4096
    /// The most bytes of metadata one listing or search reads (4 MiB).
    public static let maximumCatalogBytes = 4_194_304
    /// The largest single extended attribute (64 KiB).
    public static let maximumAttributeBytes = 65_536
    /// The deepest directory nesting that is walked.
    public static let maximumDepth = 64

    private static func check(_ code: Int32) throws {
        guard code == 0 else {
            if code == E2BIG || code == ERANGE { throw MountedCatalogError.limitExceeded }
            throw MountedCatalogError.os(code)
        }
    }
    private static func validatePath(_ path: String) throws {
        guard path.utf8.count <= 4096, path.hasPrefix("/"), !path.utf8.contains(0),
              path.count > 1, !path.hasSuffix("/"), !path.contains("//"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw MountedCatalogError.invalidInput
        }
    }
    private static func open(_ path: String, root: Bool) throws -> Int32 {
        try validatePath(path)
        var fd: Int32 = -1
        try check(path.withCString { mcpfs_catalog_open($0, root ? 1 : 0, &fd) })
        return fd
    }
    private static func verify(_ path: String, fd: Int32, root: Bool) throws {
        try check(path.withCString { mcpfs_catalog_verify($0, fd, root ? 1 : 0) })
    }
    private static func attribute(_ fd: Int32, _ name: String, optional: Bool = false) throws -> Data? {
        var bytes = Data(count: maximumAttributeBytes), used = 0
        let code = bytes.withUnsafeMutableBytes { raw in
            name.withCString { mcpfs_catalog_attribute(fd, $0,
                raw.bindMemory(to: UInt8.self).baseAddress, maximumAttributeBytes, &used) }
        }
        if code == ENODATA && optional { return nil }
        try check(code)
        guard used <= bytes.count else { throw MountedCatalogError.invalidMetadata }
        return Data(bytes.prefix(used))
    }
    private static func string(_ fd: Int32, _ name: String, optional: Bool = false) throws -> String? {
        guard let data = try attribute(fd, name, optional: optional) else { return nil }
        guard let value = String(data: data, encoding: .utf8) else { throw MountedCatalogError.invalidMetadata }
        return value
    }
    private static func read(_ fd: Int32, path: String) throws -> MountedEntry {
        guard let rawKind = try string(fd, "user.mcp.kind"), let kind = MountedEntry.Kind(rawValue: rawKind),
              let origin = try string(fd, "user.mcp.origin"), !origin.isEmpty,
              let key = try string(fd, kind == .tool ? "user.mcp.name" : "user.mcp.uri"), !key.isEmpty else {
            throw MountedCatalogError.invalidMetadata
        }
        var metadataSize: Int?
        if kind == .tool {
            guard let raw = try string(fd, "user.mcp.tool_metadata_size"), let size = Int(raw),
                  size >= 0, size <= maximumCatalogBytes, String(size) == raw else {
                throw MountedCatalogError.invalidMetadata
            }
            metadataSize = size
        }
        return .init(path: path, kind: kind, remoteKey: key, origin: origin,
                     displayName: try string(fd, "user.mcp.display_name", optional: true),
                     summary: try string(fd, "user.mcp.description", optional: true),
                     toolMetadataBytes: metadataSize)
    }

    /// Reads the metadata of one file on an MCPFS mount.
    public static func inspect(path: String) throws -> MountedEntry {
        let fd = try open(path, root: false)
        defer { _ = Glibc.close(fd) }
        let entry = try read(fd, path: path)
        try verify(path, fd: fd, root: false)
        return entry
    }

    /// The original catalog tool metadata, including original JSON numbers.
    /// Linux's 64-KiB xattr bound is explicit; oversized values are rejected.
    /// Even an executable script projection is never opened or executed.
    public static func toolHelp(path: String) throws -> Data {
        let fd = try open(path, root: false)
        defer { _ = Glibc.close(fd) }
        guard try string(fd, "user.mcp.kind") == "tool",
              let bytes = try attribute(fd, "user.mcp.tool_metadata") else {
            throw MountedCatalogError.invalidMetadata
        }
        try verify(path, fd: fd, root: false)
        return bytes
    }

    private static func list(_ fd: Int32, remaining: Int) throws -> [String] {
        var bytes = [CChar](repeating: 0, count: 1_048_576), used = 0, count = 0
        let capacity = bytes.count
        try check(mcpfs_catalog_list(fd, &bytes, capacity, remaining, &used, &count))
        let data = bytes.prefix(used).map { UInt8(bitPattern: $0) }
        let parts = data.split(separator: 0, omittingEmptySubsequences: true)
        guard parts.count == count else { throw MountedCatalogError.invalidMetadata }
        let names = try parts.map { part -> String in
            guard part.allSatisfy({ $0 < 128 }), let name = String(bytes: part, encoding: .utf8) else {
                throw MountedCatalogError.invalidMetadata
            }
            return name
        }
        guard Set(names.map { Data($0.utf8) }).count == names.count else { throw MountedCatalogError.invalidMetadata }
        return names.sorted()
    }

    // Same fields and skill/alias rules as VirtualFilesystem.search. String
    // matching is for search only; retained origin and remote keys are exact.
    static func matches(_ entry: MountedEntry, relativePath: String, layout: String,
                        query: String, kinds: Set<MountedEntry.Kind>) -> Bool {
        let parts = relativePath.split(separator: "/")
        if layout == "merged", !["resources", "tools", "skills"].contains(parts.first.map(String.init) ?? "") { return false }
        guard kinds.contains(entry.kind) else { return false }
        if entry.kind == .skill {
            guard (layout == "merged" ? parts.first : parts.dropFirst().first) == "skills",
                  entry.remoteKey.utf8.suffix(9).elementsEqual("/SKILL.md".utf8) else { return false }
        }
        return query.isEmpty || [entry.displayName ?? entry.remoteKey, entry.summary ?? ""].contains {
            $0.range(of: query, options: [.caseInsensitive, .literal]) != nil
        }
    }

    /// Search the frozen mounted catalog. Match text uses the same fields as the
    /// VFS (display name or remote key, and description), never file contents.
    /// The complete canonical search projection is visited before returning;
    /// merged named-server aliases are skipped. Truncation applies only to
    /// results; an incomplete or changed projection is an error.
    public static func search(root path: String, query: String,
        kinds: Set<MountedEntry.Kind> = [.resource, .tool, .skill], limit: Int = 100) throws -> MountedSearchResult {
        guard query.utf8.count <= 4096, (1...maximumEntries).contains(limit), !kinds.isEmpty else {
            throw MountedCatalogError.invalidInput
        }
        let root = try open(path, root: true)
        defer { _ = Glibc.close(root) }
        guard try string(root, "user.mcp.catalog_version") == "1",
              let layout = try string(root, "user.mcp.layout"), ["flat", "hierarchical", "merged"].contains(layout) else {
            throw MountedCatalogError.unsupportedCatalog
        }
        var scanned = 1, charged = 0, results: [MountedEntry] = []
        func charge(_ size: Int) throws {
            guard size <= maximumCatalogBytes - charged else { throw MountedCatalogError.limitExceeded }
            charged += size
        }
        func walk(_ fd: Int32, relative: String, depth: Int) throws {
            guard depth <= maximumDepth else { throw MountedCatalogError.limitExceeded }
            try Task.checkCancellation()
            let names = try list(fd, remaining: maximumEntries - scanned)
            scanned += names.count
            for name in names {
                try Task.checkCancellation()
                let nextPath = relative + "/" + name
                guard nextPath.utf8.count <= 3000, path.utf8.count + nextPath.utf8.count <= 4096 else {
                    throw MountedCatalogError.limitExceeded
                }
                try charge(nextPath.utf8.count)
                // Named trees alias the merged trees and must not duplicate
                // search results. All search roots are actual mountpoints.
                if layout == "merged", depth == 0, !["resources", "tools", "skills"].contains(name) { continue }
                var child: Int32 = -1, directory: Int32 = 0
                try check(name.withCString { mcpfs_catalog_child(root, fd, $0, &child, &directory) })
                defer { _ = Glibc.close(child) }
                if directory == 1 {
                    try walk(child, relative: nextPath, depth: depth + 1)
                } else {
                    try charge(path.utf8.count)
                    let entry = try read(child, path: path + nextPath)
                    for size in [entry.remoteKey.utf8.count, entry.origin.utf8.count,
                                 entry.displayName?.utf8.count ?? 0, entry.summary?.utf8.count ?? 0] { try charge(size) }
                    if matches(entry, relativePath: nextPath, layout: layout, query: query, kinds: kinds) {
                        results.append(entry)
                    }
                }
            }
        }
        try walk(root, relative: "", depth: 0)
        try verify(path, fd: root, root: true)
        results.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        return .init(entries: Array(results.prefix(limit)), truncated: results.count > limit, scannedEntries: scanned)
    }
}
