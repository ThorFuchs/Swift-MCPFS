// SPDX-License-Identifier: Apache-2.0
import Foundation
import MCP
import MCPFilesystem

/// One page of a dynamic skill's directory, as admitted by the reader.
struct DynamicSkillDirectoryPage: Sendable {
    let directory: String, cursor: String?, nextCursor: String?
    let children: [DynamicSkillChild]
    let encodedBytes: Int
}

/// A single-use, bounded traversal of one dynamic skill's directory tree
/// through `resources/directory/read`.
///
/// Exact byte identity, no URL normalization, no reads outside the skill's
/// root. URIs with percent escapes, queries, fragments, backslashes or
/// non-`skill://` schemes are refused. A failed or cancelled page retires the
/// traversal for good: there is no retry.
actor DynamicSkillDirectoryReader {
    private let client: Client, skill: Skill
    private let root: Data
    private var pending: Set<Data>, seen: Set<Data>, files: Set<Data> = []
    private var active: Data?, cursor: String?, cursors: Set<Data> = []
    private var pages = 0, bytes = 0, busy = false, failed = false, sealed = false
    private let pageLimit: Int, byteLimit: Int

    init(client: Client, skill: Skill, maximumPages: Int, maximumBytes: Int) throws {
        guard case .dynamic = skill.resources, Self.valid(skill.uri),
              skill.uri.utf8.suffix(9).elementsEqual("/SKILL.md".utf8),
              (1...128).contains(maximumPages), (1...4_194_304).contains(maximumBytes) else {
            throw SDKProjectionError.invalidSkillManifest
        }
        let root = Data(skill.uri.utf8.dropLast(9))
        guard root.count > 8, root.count <= maximumBytes else { throw SDKProjectionError.invalidSkillManifest }
        self.client = client; self.skill = skill; self.root = root
        pending = [root]; seen = [root]; bytes = root.count
        pageLimit = maximumPages; byteLimit = maximumBytes
    }

    static func valid(_ uri: String) -> Bool {
        let b = uri.utf8
        guard b.count <= 3000, b.starts(with: "skill://".utf8),
              !b.contains(where: { $0 < 33 || [35, 37, 63, 92, 127].contains($0) }) else { return false }
        let pieces = b.dropFirst(8).split(separator: 47, omittingEmptySubsequences: false)
        return !pieces.isEmpty && pieces.allSatisfy { !$0.isEmpty && !$0.elementsEqual([46]) && !$0.elementsEqual([46, 46]) }
    }

    private func charge(_ n: Int) throws {
        guard n >= 0, n <= byteLimit - bytes else { throw SDKProjectionError.invalidSkillManifest }
        bytes += n
    }

    /// Reads the next page of the next observed directory, or returns `nil`
    /// when every observed directory was read completely.
    func nextPage() async throws -> DynamicSkillDirectoryPage? {
        guard !busy, !failed, !sealed else { throw SDKProjectionError.invalidSkillManifest }
        guard let directory = active ?? pending.min(by: { $0.lexicographicallyPrecedes($1) }) else { return nil }
        busy = true
        defer { busy = false }
        do {
            guard pages < pageLimit else { throw FilesystemError.limitExceeded }
            pages += 1
            let uri = String(decoding: directory, as: UTF8.self), inputCursor = cursor
            let result = try await client.readResourceDirectory(uri: uri, cursor: inputCursor)
            try Task.checkCancellation()
            guard result.resources.count <= 1024 else { throw SDKProjectionError.invalidSkillManifest }
            var prefix = directory; prefix.append(47)
            var children: [DynamicSkillChild] = []
            for child in result.resources {
                let key = Data(child.uri.utf8), mime = child.mimeType
                guard !child.name.isEmpty, Self.valid(child.uri),
                      key.starts(with: prefix), key.count > prefix.count, !key.dropFirst(prefix.count).contains(47),
                      seen.count < 1024, !seen.contains(key),
                      key.dropFirst(root.count).filter({ $0 == 47 }).count <= 32 else {
                    throw SDKProjectionError.invalidSkillManifest
                }
                for n in [key.count, child.name.utf8.count, mime?.utf8.count ?? 0] { try charge(n) }
                seen.insert(key)
                if mime == ReadResourceDirectory.directoryMIMEType {
                    pending.insert(key)
                } else {
                    guard files.count < 512,
                          key == Data(skill.uri.utf8) || !key.suffix(9).elementsEqual("/SKILL.md".utf8) else {
                        throw SDKProjectionError.invalidSkillManifest
                    }
                    files.insert(key)
                }
                children.append(.init(uri: child.uri, mimeType: mime))
            }
            if let next = result.nextCursor {
                guard cursors.insert(Data(next.utf8)).inserted else { throw SDKProjectionError.invalidSkillManifest }
                try charge(next.utf8.count); cursor = next; active = directory
            } else {
                pending.remove(directory); cursor = nil; active = nil; cursors.removeAll()
            }
            return .init(directory: uri, cursor: inputCursor, nextCursor: cursor, children: children,
                         encodedBytes: try SDKJSON.encode(result).count)
        } catch { failed = true; throw error }
    }

    /// Seals the traversal and returns the read permission for exactly the
    /// observed files. Fails unless every directory was read completely and
    /// the skill's `SKILL.md` was observed.
    func finish() throws -> DynamicSkillReadAuthority {
        guard !busy, !failed, !sealed, pending.isEmpty, active == nil, files.contains(Data(skill.uri.utf8)) else {
            throw SDKProjectionError.invalidSkillManifest
        }
        sealed = true
        return .init(skill: skill, keys: files)
    }
}
