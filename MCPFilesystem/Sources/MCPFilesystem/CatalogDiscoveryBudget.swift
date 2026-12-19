// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Local discovery accounting across all listings of one mount. Not a wire or RSS limit.
/// Cursors are opaque exact UTF-8 bytes; even an empty cursor is valid once per listing.
public struct CatalogDiscoveryBudget: Sendable {
    private let maximumPages: Int, maximumEntries: Int, maximumBytes: Int
    private var pages = 0, entries = 0, bytes = 0
    private var cursors: Set<Data> = []
    private var identities: [String: Set<Data>] = [:]

    /// Creates a budget. Every limit must be positive.
    public init(maximumPages: Int, maximumEntries: Int, maximumBytes: Int) throws {
        guard maximumPages > 0, maximumEntries > 0, maximumBytes > 0 else { throw FilesystemError.invalidCatalog }
        self.maximumPages = maximumPages; self.maximumEntries = maximumEntries; self.maximumBytes = maximumBytes
    }

    /// Reset cursor cycle detection, but never refund the global page or byte budget.
    public mutating func beginListing() { cursors.removeAll() }

    /// Charges one listing page.
    /// - Throws: ``FilesystemError/limitExceeded`` past the page limit.
    public mutating func beginPage() throws {
        try Task.checkCancellation()
        guard pages < maximumPages else { throw FilesystemError.limitExceeded }
        pages += 1
    }

    /// Admits a page's next cursor and returns it, or `nil` at the end.
    /// - Throws: ``FilesystemError/invalidCatalog`` when a cursor repeats.
    public mutating func continuation(_ cursor: String?) throws -> String? {
        try Task.checkCancellation()
        guard let cursor else { return nil }
        let identity = Data(cursor.utf8)
        guard !cursors.contains(identity) else { throw FilesystemError.invalidCatalog }
        try charge(identity.count)
        cursors.insert(identity)
        return cursor
    }

    /// Count all observed entries, including entries intentionally not projected.
    public mutating func admit(_ kind: CatalogItem.Kind, key: String, metadataBytes: Int = 0) throws {
        try admit(namespace: kind.rawValue, key: key, metadataBytes: metadataBytes)
    }

    /// Templates are metadata, not concrete resource URIs. Count every listed
    /// template against the same global ledger without conflating identities.
    public mutating func admitTemplate(_ key: String, metadataBytes: Int = 0) throws {
        try admit(namespace: "resource-template", key: key, metadataBytes: metadataBytes)
    }

    /// Dynamic directory traversal shares the mount-wide accounting even for
    /// directories which never become projected files.
    mutating func admitDynamicDirectory(_ key: String) throws {
        try admit(namespace: "dynamic-skill-directory", key: key, metadataBytes: 0)
    }

    private mutating func admit(namespace: String, key: String, metadataBytes: Int) throws {
        try Task.checkCancellation()
        let identity = Data(key.utf8)
        guard !identity.isEmpty, metadataBytes >= 0 else { throw FilesystemError.invalidCatalog }
        guard identities[namespace]?.contains(identity) != true else { throw FilesystemError.duplicateIdentity }
        guard entries < maximumEntries, identity.count <= maximumBytes - bytes,
              metadataBytes <= maximumBytes - bytes - identity.count else { throw FilesystemError.limitExceeded }
        entries += 1; bytes += identity.count + metadataBytes
        identities[namespace, default: []].insert(identity)
    }

    /// Additional logical metadata, e.g. one serialized skill manifest before retaining it.
    public mutating func charge(_ amount: Int) throws {
        try Task.checkCancellation()
        guard amount >= 0, amount <= maximumBytes - bytes else { throw FilesystemError.limitExceeded }
        bytes += amount
    }
}
