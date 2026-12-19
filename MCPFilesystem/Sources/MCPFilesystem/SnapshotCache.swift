// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Caching requires both explicit host opt-in and an explicit lifetime from the
/// backend. Entries never cross mount or read-kind boundaries. A backend must
/// not advertise a cache lifetime for data that cannot safely be reused.
public struct FilesystemCachePolicy: Sendable {
    /// The most cached snapshots.
    public let maximumEntries: Int
    /// The most cached bytes in total.
    public let maximumBytes: Int
    /// The longest any snapshot stays cached, at most 30 seconds.
    public let maximumTTL: Duration
    /// Creates a cache policy.
    /// - Throws: ``FilesystemError/invalidCatalog`` when a value is not
    ///   positive or `maximumTTL` exceeds 30 seconds.
    public init(maximumEntries: Int = 256, maximumBytes: Int = 16_777_216,
                maximumTTL: Duration = .seconds(30)) throws {
        guard maximumEntries > 0, maximumBytes > 0, maximumTTL > .zero,
              maximumTTL <= .seconds(30) else { throw FilesystemError.invalidCatalog }
        self.maximumEntries = maximumEntries; self.maximumBytes = maximumBytes; self.maximumTTL = maximumTTL
    }
}

/// The bytes of one resource or skill-file read, with how long they may be cached.
public struct ResourceSnapshot: Sendable {
    /// The file bytes.
    public let bytes: Data
    /// Nil or nonpositive means no cache admission. No implicit default TTL.
    public let cacheLifetime: Duration?
    /// Optional absolute freshness deadline from the backend receipt boundary.
    public let cacheDeadline: ContinuousClock.Instant?
    /// Creates a snapshot. Without a lifetime or deadline it is never cached.
    public init(bytes: Data, cacheLifetime: Duration? = nil, cacheDeadline: ContinuousClock.Instant? = nil) {
        self.bytes = bytes; self.cacheLifetime = cacheLifetime; self.cacheDeadline = cacheDeadline
    }
    /// How long the snapshot may still be cached at `now`, or `nil` if not at all.
    public func remainingLifetime(at now: ContinuousClock.Instant) -> Duration? {
        if let deadline = cacheDeadline {
            let remaining = now.duration(to: deadline)
            guard remaining > .zero else { return nil }
            return cacheLifetime.map { min($0, remaining) } ?? remaining
        }
        return cacheLifetime
    }
}

/// Actor-confined cache ledger. Open handles have their own reservations and
/// continue to own their snapshots after eviction/invalidation.
struct SnapshotCache {
    struct Key: Hashable {
        let mount: String
        let kind: CatalogItem.Kind
        let uri: Data
    }
    private struct Record {
        let data: Data, expires: ContinuousClock.Instant, charge: Int
    }
    let policy: FilesystemCachePolicy
    private var ready: [Key: Record] = [:], lru: [Key] = []
    private var pending: [Key: UUID] = [:]
    private var used = 0

    init(policy: FilesystemCachePolicy) { self.policy = policy }

    mutating func lookup(_ key: Key, now: ContinuousClock.Instant) -> Data? {
        guard let record = ready[key] else { return nil }
        if now >= record.expires { remove(key); return nil }
        lru.removeAll { $0 == key }; lru.append(key)
        return record.data
    }

    /// The newest-started fetch for a key owns cache publication. Older callers
    /// can still receive their own snapshot but cannot overwrite newer cache state.
    mutating func begin(_ key: Key) -> UUID {
        let ticket = UUID(); pending[key] = ticket; return ticket
    }

    mutating func abandon(_ key: Key, ticket: UUID) {
        if pending[key] == ticket { pending.removeValue(forKey: key) }
    }

    mutating func finish(_ key: Key, ticket: UUID, bytes: Data, lifetime: Duration?, now: ContinuousClock.Instant) {
        guard pending[key] == ticket else { return }
        pending.removeValue(forKey: key)
        remove(key)
        guard let lifetime, lifetime > .zero else { return }
        let max = policy.maximumBytes
        let nameBytes = key.mount.utf8.count
        guard nameBytes <= max, key.uri.count <= max - nameBytes,
              bytes.count <= max - nameBytes - key.uri.count else { return }
        let charge = nameBytes + key.uri.count + bytes.count
        while !lru.isEmpty && (ready.count >= policy.maximumEntries || charge > max - used) {
            remove(lru[0])
        }
        ready[key] = Record(data: bytes, expires: now.advanced(by: min(lifetime, policy.maximumTTL)), charge: charge)
        used += charge; lru.append(key)
    }

    /// Detach pending publications as well as ready entries. No stale fill after
    /// invalidation, even if a backend ignores cancellation and completes later.
    mutating func invalidate(mount: String, uri: Data? = nil) {
        let matches: (Key) -> Bool = { $0.mount == mount && (uri == nil || $0.uri == uri) }
        for key in Array(ready.keys).filter(matches) { remove(key) }
        pending = pending.filter { !matches($0.key) }
    }

    private mutating func remove(_ key: Key) {
        if let prior = ready.removeValue(forKey: key) { used -= prior.charge }
        lru.removeAll { $0 == key }
    }
}
