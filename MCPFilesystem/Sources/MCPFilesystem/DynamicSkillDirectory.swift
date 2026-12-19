// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Directory entries already admitted by the SDK extension owner. A dynamic
/// declaration is NOT a digest-bearing fixed manifest and never grants execution.
public struct DynamicSkillChild: Sendable {
    /// The child's `skill://` URI. A URI ending in `/` is a subdirectory.
    public let uri: String
    /// The child's MIME type, if any.
    public let mimeType: String?
    /// Creates a directory entry.
    public init(uri: String, mimeType: String? = nil) { self.uri = uri; self.mimeType = mimeType }
}

/// One bounded discovery transaction for one originating server and skill root.
/// Construct only after explicit dynamic-skill opt-in and directoryRead=true.
/// Directory pages must be supplied in order by the SDK owner. No fetches here.
public struct DynamicSkillDirectory: Sendable {
    /// The skill's `SKILL.md` URI.
    public let root: String
    /// The identity of the originating server's mount.
    public let origin: UUID
    private let directory: Data
    private let maximumFiles: Int, maximumEntries: Int, maximumPages: Int, maximumBytes: Int, maximumDepth: Int
    private let fixedKeys: Set<Data>
    private var pending: Set<Data>, complete: Set<Data> = [], seen: Set<Data> = []
    private var files: [Data: String] = [:]
    private var active: Data?, expectedCursor: Data?, cursors: Set<Data> = []
    private var pages = 0, used = 0

    /// Starts a discovery transaction for one dynamic skill.
    ///
    /// - Parameters:
    ///   - root: The skill's `SKILL.md` URI.
    ///   - origin: The identity of the originating server's mount.
    ///   - fixedKeys: URIs owned by fixed manifests; the dynamic tree may not
    ///     overlap them.
    ///   - maximumFiles: The most files.
    ///   - maximumEntries: The most directory entries, files included.
    ///   - maximumPages: The most listing pages.
    ///   - maximumBytes: The most URI bytes in total.
    ///   - maximumDepth: The deepest nesting, 1 to 32.
    public init(root: String, origin: UUID, fixedKeys: Set<Data> = [], maximumFiles: Int = 512,
                maximumEntries: Int = 1024, maximumPages: Int = 128,
                maximumBytes: Int = 4_194_304, maximumDepth: Int = 32) throws {
        guard Self.valid(root), root.utf8.suffix(9).elementsEqual("/SKILL.md".utf8),
              maximumFiles > 0, maximumEntries >= maximumFiles, maximumPages > 0,
              maximumBytes > 0, (1...32).contains(maximumDepth) else {
            throw ResourceFidelityError.invalidDynamicDirectory
        }
        let dir = Data(root.utf8.dropLast(9))
        var prefix = dir; prefix.append(47)
        guard dir.count > 8, !fixedKeys.contains(where: { $0 == dir || $0.starts(with: prefix) }),
              !fixedKeys.contains(where: { key in
                  guard key.suffix(9).elementsEqual("/SKILL.md".utf8) else { return false }
                  var enclosing = Data(key.dropLast(9)); enclosing.append(47)
                  return dir.starts(with: enclosing)
              }), dir.count <= maximumBytes else {
            throw ResourceFidelityError.conflictingSkillAuthority
        }
        self.root = root; self.origin = origin; self.directory = dir; self.pending = [dir]; self.seen = [dir]
        self.fixedKeys = fixedKeys; self.maximumFiles = maximumFiles; self.maximumEntries = maximumEntries
        self.maximumPages = maximumPages; self.maximumBytes = maximumBytes; self.maximumDepth = maximumDepth
        self.used = dir.count
    }

    /// Pending paths are exact bytes, sorted deterministically. One directory
    /// must finish all pages before another begins; no interleaved cursors.
    public var nextDirectory: String? {
        (active ?? pending.min(by: { $0.lexicographicallyPrecedes($1) })).map { String(decoding: $0, as: UTF8.self) }
    }
    /// The cursor to send with the next page of ``nextDirectory``, if any.
    public var nextCursor: String? { expectedCursor.map { String(decoding: $0, as: UTF8.self) } }

    /// Admits one listing page of ``nextDirectory``. On failure nothing changes.
    public mutating func admit(directory uri: String, cursor: String?, children: [DynamicSkillChild], nextCursor: String?) throws {
        // Atomic publication of each page; on any failure leave the ledger as-is.
        var next = self
        try next.admitPage(uri, cursor: cursor, children: children, nextCursor: nextCursor)
        self = next
    }

    private mutating func charge(_ count: Int) throws {
        guard count >= 0, count <= maximumBytes - used else { throw FilesystemError.limitExceeded }
        used += count
    }
    private mutating func admitPage(_ uri: String, cursor: String?, children: [DynamicSkillChild], nextCursor: String?) throws {
        try Task.checkCancellation()
        let key = Data(uri.utf8)
        guard pending.contains(key), !complete.contains(key), active == nil || active == key,
              nextDirectory.map({ Data($0.utf8) }) == key,
              expectedCursor == cursor.map({ Data($0.utf8) }) else { throw ResourceFidelityError.invalidDynamicDirectory }
        guard pages < maximumPages else { throw FilesystemError.limitExceeded }
        pages += 1; active = key
        var prefix = key; prefix.append(47)
        for child in children {
            try Task.checkCancellation()
            let value = Data(child.uri.utf8)
            guard Self.valid(child.uri), value.starts(with: prefix), value.count > prefix.count,
                  !value.dropFirst(prefix.count).contains(47), !seen.contains(value) else {
                throw ResourceFidelityError.invalidDynamicDirectory
            }
            // Fixed-manifest claims are never extended or replaced by live listings.
            guard !fixedKeys.contains(value) else { throw ResourceFidelityError.conflictingSkillAuthority }
            let depth = value.dropFirst(directory.count).filter { $0 == 47 }.count
            guard depth <= maximumDepth, seen.count < maximumEntries else { throw FilesystemError.limitExceeded }
            try charge(value.count); try charge(child.mimeType?.utf8.count ?? 0)
            seen.insert(value)
            if child.mimeType?.utf8.elementsEqual("inode/directory".utf8) == true {
                pending.insert(value)
            } else {
                // A nested SKILL.md must be separately admitted, not treated as
                // another activated skill or silently shadow a fixed entry.
                guard value == Data(root.utf8) || !value.suffix(9).elementsEqual("/SKILL.md".utf8) else {
                    throw ResourceFidelityError.conflictingSkillAuthority
                }
                guard files.count < maximumFiles else { throw FilesystemError.limitExceeded }
                files[value] = child.uri
            }
        }
        if let nextCursor {
            let cursor = Data(nextCursor.utf8)
            guard cursors.insert(cursor).inserted else { throw ResourceFidelityError.invalidDynamicDirectory }
            try charge(cursor.count); expectedCursor = cursor
        } else {
            pending.remove(key); complete.insert(key); active = nil; expectedCursor = nil; cursors.removeAll()
        }
        try Task.checkCancellation()
    }
    /// Only complete trees publish. The result is a scoped read allowlist,
    /// NOT integrity verification or persisted approval. The SDK must verify
    /// frontmatter on every dynamic root load and exact origin on all reads.
    public func finish() throws -> [String] {
        try Task.checkCancellation()
        guard pending.isEmpty, active == nil, files[Data(root.utf8)] != nil else {
            throw ResourceFidelityError.invalidDynamicDirectory
        }
        return files.sorted { $0.key.lexicographicallyPrecedes($1.key) }.map(\.value)
    }
    /// Transfer the whole completed traversal charge atomically, including
    /// non-projected directories, pages, MIME metadata and opaque cursors.
    fileprivate func chargeDiscovery(to budget: inout CatalogDiscoveryBudget) throws {
        _ = try finish()
        var next = budget
        for _ in 0..<pages { try next.beginPage() }
        var identityBytes = 0
        for key in seen {
            try Task.checkCancellation()
            let uri = String(decoding: key, as: UTF8.self)
            if files[key] != nil { try next.admit(.skill, key: uri) }
            else { try next.admitDynamicDirectory(uri) }
            identityBytes += key.count // bounded by the checked local used charge
        }
        try next.charge(used - identityBytes)
        budget = next
    }

    // Conservative profile: byte-exact skill:// paths. Percent escapes (alias
    // ambiguity), query/fragment, backslash, empty/dot/dot-dot segments denied.
    private static func valid(_ uri: String) -> Bool {
        let bytes = uri.utf8
        guard bytes.count <= 3000, bytes.starts(with: "skill://".utf8),
              !bytes.contains(where: { $0 < 33 || [37,63,35,92,127].contains($0) }) else { return false }
        let parts = bytes.dropFirst(8).split(separator: 47, omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && !$0.elementsEqual([46]) && !$0.elementsEqual([46,46]) }
    }
}

/// Registry of complete dynamic directories for one mount-origin. Dynamic
/// subtrees cannot overlap each other or any retained fixed-manifest claims.
/// No URI scheme or matching name can confer another server's authority.
public struct DynamicSkillRegistry: Sendable {
    /// The identity of the mount whose skills this registry holds.
    public let origin: UUID
    private let fixedKeys: Set<Data>
    private var roots: Set<Data> = []
    /// Every admitted file: URI bytes to the owning `SKILL.md` URI.
    public private(set) var files: [Data: String] = [:]
    /// Creates an empty registry for one mount.
    public init(origin: UUID, fixedKeys: Set<Data> = []) { self.origin = origin; self.fixedKeys = fixedKeys }
    /// Registers a complete directory, charging its files to `budget`.
    public mutating func register(_ tree: DynamicSkillDirectory, budget: inout CatalogDiscoveryBudget) throws {
        guard tree.origin == origin else { throw ResourceFidelityError.conflictingSkillAuthority }
        let root = Data(tree.root.utf8.dropLast(9))
        var prefix = root; prefix.append(47)
        guard !roots.contains(where: { prior in
            var outer = prior; outer.append(47)
            return prior == root || prior.starts(with: prefix) || root.starts(with: outer)
        }), !fixedKeys.contains(where: { $0 == root || $0.starts(with: prefix) }) else {
            throw ResourceFidelityError.conflictingSkillAuthority
        }
        var next = budget, nextFiles = files
        try tree.chargeDiscovery(to: &next)
        for uri in try tree.finish() {
            try Task.checkCancellation()
            let key = Data(uri.utf8)
            guard nextFiles[key] == nil, !fixedKeys.contains(key) else { throw ResourceFidelityError.conflictingSkillAuthority }
            nextFiles[key] = tree.root
        }
        try Task.checkCancellation()
        roots.insert(root); files = nextFiles; budget = next
    }
}
