// SPDX-License-Identifier: Apache-2.0
import Foundation

/// How a ``VirtualFilesystem`` arranges its paths.
public enum NamespaceLayout: Sendable {
    /// `/<mount>/resources`, `/<mount>/tools` and `/<mount>/skills`, the
    /// original layout.
    case flat
    /// One directory per server, using the named-server path rules of
    /// OpenAI MCPFS for bounded names.
    case hierarchical
    /// `/resources`, `/tools` and `/skills` across all servers, plus one
    /// directory per server.
    case merged
}

/// A host-supplied SHA-256 implementation. No independent crypto engine in the VFS.
/// The provider must return the 32-byte digest of the exact supplied bytes.
public struct NamespaceHashing: Sendable {
    private let sha256: @Sendable (Data) throws -> Data
    /// Creates hashing from a SHA-256 function that returns 32 bytes.
    public init(sha256: @escaping @Sendable (Data) throws -> Data) { self.sha256 = sha256 }
    func name(_ prefix: String, bytes: Data) throws -> String {
        let digest = try sha256(bytes)
        guard digest.count == 32 else { throw FilesystemError.invalidCatalog }
        let hex = Array("0123456789abcdef".utf8)
        return prefix + String(decoding: digest.flatMap { [hex[Int($0 >> 4)], hex[Int($0 & 15)]] }, as: UTF8.self)
    }
}

/// Independent implementation of the observable namespace contract of
/// openai/mcpfs@48b359f59fb58b7d679594d42dadaa205fd2e62c (Apache-2.0).
/// Long names require explicit hashing; bounded raw input is a local policy.
public enum NamespaceProjection {
    private static let maximumInput = 65_536
    /// Encodes `text` as one safe path component: reserved bytes are escaped,
    /// and names over 255 bytes are hashed (which needs `hashing`).
    public static func component(_ text: String, hashing: NamespaceHashing? = nil) throws -> String {
        try encode(text.utf8, hashing: hashing)
    }

    static func boundedName(_ text: String, hashing: NamespaceHashing?) throws -> String {
        if text.utf8.count <= 255 { return text }
        guard let hashing else { throw FilesystemError.limitExceeded }
        return try hashing.name("~sha256-", bytes: Data(text.utf8))
    }

    private static func encode<C: Collection>(_ bytes: C, hashing: NamespaceHashing?) throws -> String where C.Element == UInt8 {
        if bytes.isEmpty { return "~empty" }
        guard bytes.count <= (hashing == nil ? 255 : maximumInput) else { throw FilesystemError.limitExceeded }
        let dots = bytes.elementsEqual([46]) || bytes.elementsEqual([46, 46])
        let hex = Array("0123456789ABCDEF".utf8)
        var result: [UInt8] = []
        for b in bytes {
            let literal = (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b)
                || b == 45 || b == 95 || (b == 46 && !dots)
            if literal { result.append(b) }
            else { result.append(contentsOf: [37, hex[Int(b >> 4)], hex[Int(b & 15)]]) }
            if hashing == nil && result.count > 255 { throw FilesystemError.limitExceeded }
        }
        return try boundedName(String(decoding: result, as: UTF8.self), hashing: hashing)
    }

    /// Preserve original spelling: no URL parsing, percent decoding, case folding,
    /// Unicode normalization, or dot-segment resolution.
    public static func uriComponents(_ uri: String, hashing: NamespaceHashing? = nil) throws -> [String] {
        guard uri.utf8.count <= (hashing == nil ? 3000 : maximumInput) else { throw FilesystemError.limitExceeded }
        let bytes = Array(uri.utf8)
        guard let colon = bytes.firstIndex(of: 58) else { return ["~raw", try encode(bytes, hashing: hashing)] }
        var parts = [try encode(bytes[..<colon], hashing: hashing)]
        var rest = bytes[(colon + 1)...]
        if rest.starts(with: [47, 47]) { rest = rest.dropFirst(2) }
        else { parts.append("~opaque") }
        let end = rest.firstIndex(where: { $0 == 63 || $0 == 35 }) ?? rest.endIndex
        let suffix = rest[end...]
        let segments = rest[..<end].split(separator: 47, omittingEmptySubsequences: false)
        let effective = segments.isEmpty ? [rest[..<end]] : segments
        var length = parts.reduce(0) { $0 + $1.utf8.count + 1 }
        for (index, segment) in effective.enumerated() {
            var part = try encode(segment, hashing: hashing)
            if index == effective.count - 1 && !suffix.isEmpty {
                part = try boundedName(part + "~suffix" + encode(suffix, hashing: hashing), hashing: hashing)
            }
            length += part.utf8.count + 1
            if length > 3000 {
                guard let hashing else { throw FilesystemError.limitExceeded }
                return [parts[0], try hashing.name("~uri-", bytes: Data(bytes))]
            }
            parts.append(part)
        }
        return parts
    }

    struct Plan {
        let directories: [String]
        let files: [(path: String, item: Int)]
    }

    /// Plan only actual named-server paths; aliases retain the same item authority.
    /// Charge every unique directory and file path before retaining it. Final VFS
    /// admission also charges full paths, metadata and remote keys.
    static func plan(_ items: [CatalogItem], maximumNodes: Int, maximumBytes: Int,
                     hashing: NamespaceHashing? = nil) throws -> Plan {
        guard maximumNodes >= 0, maximumBytes >= 0, items.count <= maximumNodes else { throw FilesystemError.limitExceeded }
        var files: [String: Int] = [:], directories: Set<String> = []
        var bytes = 0, count = 0
        func reserve(_ path: String) throws {
            guard count < maximumNodes, path.utf8.count <= maximumBytes - bytes else { throw FilesystemError.limitExceeded }
            count += 1; bytes += path.utf8.count
        }
        func insert(_ parts: [String], item: Int) throws {
            var path = ""
            for (index, part) in parts.enumerated() {
                path += "/" + part
                guard path.utf8.count <= 3000 else { throw FilesystemError.limitExceeded }
                if index + 1 < parts.count {
                    if !directories.contains(path) { try reserve(path); directories.insert(path) }
                } else {
                    guard files[path] == nil else { throw FilesystemError.duplicateIdentity }
                    try reserve(path); files[path] = item
                }
            }
        }
        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            guard !item.key.isEmpty else { throw FilesystemError.invalidCatalog }
            switch item.kind {
            case .tool: try insert(["tools", component(item.key, hashing: hashing)], item: index)
            case .resource: try insert(["resources"] + uriComponents(item.key, hashing: hashing), item: index)
            case .skill:
                let uri = try uriComponents(item.key, hashing: hashing)
                try insert(["resources"] + uri, item: index)
                let skillPath = item.key.utf8.starts(with: "skill://".utf8)
                    ? Array(uri.dropFirst()) : ["~scheme"] + uri
                try insert(["skills"] + skillPath, item: index)
            }
        }
        var projected: [(path: String, item: Int)] = []
        for (path, item) in files {
            let leaf = directories.contains(path) ? path + "/~value" : path
            guard leaf.utf8.count <= 3000 else { throw FilesystemError.limitExceeded }
            // No remote component can use a literal tilde: ~value is reserved.
            if leaf != path {
                guard 7 <= maximumBytes - bytes else { throw FilesystemError.limitExceeded }
                bytes += 7
            }
            projected.append((leaf, item))
        }
        return Plan(directories: directories.sorted(), files: projected.sorted { $0.path < $1.path })
    }
}
