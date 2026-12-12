// SPDX-License-Identifier: Apache-2.0
import Foundation

public enum SkillAuthorityError: Error, Equatable, Sendable {
    case invalidManifest, duplicateManifest, conflictingFile, incompleteNestedManifest
}

public struct FixedSkillFile: Sendable {
    public let uri: String, digest: String
    public let size: Int
    public init(uri: String, digest: String, size: Int) { self.uri = uri; self.digest = digest; self.size = size }
}

/// Shared fixed-manifest claims must agree on exact URI, digest and size.
/// The deepest declaring root owns verification, irrespective of page order.
/// This is authority selection only: SDK SkillsClient must verify actual bytes.
public struct FixedSkillAuthority: Sendable {
    public struct Selection: Sendable {
        public let root: String
        public let file: FixedSkillFile
    }
    public private(set) var selections: [Data: Selection] = [:]
    private var manifests: [Data: Set<Data>] = [:]
    public init() {}

    private static func valid(_ uri: String) -> Bool {
        let bytes = uri.utf8
        guard bytes.count <= 3000, bytes.starts(with: "skill://".utf8), !bytes.contains(0) else { return false }
        let parts = bytes.dropFirst(8).split(separator: 47, omittingEmptySubsequences: false)
        return parts.count >= 2 && parts.allSatisfy {
            !$0.isEmpty && !$0.elementsEqual([46]) && !$0.elementsEqual([46, 46])
        }
    }

    /// Admit a complete manifest atomically, counting all declarations (even
    /// shared claims) against the discovery budget. Neither ledger changes on failure.
    public mutating func register(root: String, files: [FixedSkillFile], maximumFileBytes: Int,
                                  budget: inout CatalogDiscoveryBudget) throws {
        let rootKey = Data(root.utf8), suffix = "/SKILL.md".utf8
        guard Self.valid(root), root.utf8.suffix(suffix.count).elementsEqual(suffix), maximumFileBytes > 0 else {
            throw SkillAuthorityError.invalidManifest
        }
        guard manifests[rootKey] == nil else { throw SkillAuthorityError.duplicateManifest }
        let prefix = root.utf8.dropLast("SKILL.md".utf8.count)
        var admitted = budget, next = selections, listed: Set<Data> = []
        for file in files {
            try Task.checkCancellation()
            let key = Data(file.uri.utf8), digest = file.digest.utf8
            guard Self.valid(file.uri), file.uri.utf8.starts(with: prefix), file.uri.utf8.count > prefix.count,
                  file.size >= 0, digest.count == 71, digest.starts(with: "sha256:".utf8),
                  digest.dropFirst(7).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  listed.insert(key).inserted else { throw SkillAuthorityError.invalidManifest }
            guard file.size <= maximumFileBytes else { throw FilesystemError.limitExceeded }
            // NUL is excluded from root and URI, making this exact composite claim identity unambiguous.
            try admitted.admit(.skill, key: root + "\0" + file.uri, metadataBytes: digest.count)
            if let prior = next[key] {
                guard prior.file.size == file.size, prior.file.digest.utf8.elementsEqual(digest) else {
                    throw SkillAuthorityError.conflictingFile
                }
                if prior.root.utf8.count >= root.utf8.count { continue }
            }
            next[key] = Selection(root: root, file: file)
        }
        guard listed.contains(rootKey) else { throw SkillAuthorityError.invalidManifest }
        try Task.checkCancellation()
        manifests[rootKey] = listed; selections = next; budget = admitted
    }

    /// A fixed enclosing skill must list all files of its nested skills.
    /// Call after all pages, before publishing any mount or using selections.
    public func validateNestedCompleteness() throws {
        for (root, files) in manifests {
            try Task.checkCancellation()
            let path = root.dropLast("/SKILL.md".utf8.count)
            for i in path.indices where i >= 8 && path[i] == 47 {
                try Task.checkCancellation()
                var enclosing = Data(path[..<i]); enclosing.append(contentsOf: "/SKILL.md".utf8)
                if let outer = manifests[enclosing], !files.isSubset(of: outer) {
                    throw SkillAuthorityError.incompleteNestedManifest
                }
            }
        }
    }
}
