// SPDX-License-Identifier: Apache-2.0
import Foundation

/// A change that a resource watch reported.
public enum ResourceChange: Sendable, Equatable {
    /// The resource with this URI changed; drop its cached snapshot.
    case updated(String)
    /// Something a document depends on changed; drop every cached snapshot
    /// of the mount.
    case invalidateAll
    /// A frozen catalog must be retired; do not silently republish it.
    case catalogChanged
}

/// Finite, byte-exact notification admission. SDK owns wire correlation and
/// subscription validation; this layer requires the entire host-requested watch
/// set. Partial acknowledgement is not proof of cache freshness.
public struct ResourceWatchPlan: Sendable {
    /// The resource URIs to watch.
    public let uris: [String]
    /// Whether to watch for catalog changes.
    public let catalogChanges: Bool
    private let keys: Set<Data>
    /// Creates a plan. Every URI must be admitted (`allowed`), distinct and
    /// not a skill URI, and the plan must watch something.
    public init(uris: [String], catalogChanges: Bool, allowed: Set<Data>,
                maximumURIs: Int = 256, maximumBytes: Int = 65_536) throws {
        guard (1...256).contains(maximumURIs), (1...65_536).contains(maximumBytes),
              uris.count <= maximumURIs, catalogChanges || !uris.isEmpty else { throw FilesystemError.invalidCatalog }
        var remaining = maximumBytes, keys = Set<Data>()
        for uri in uris {
            try Task.checkCancellation()
            let key = Data(uri.utf8)
            guard !key.isEmpty, !ResourceFidelity.isSkillURI(uri), allowed.contains(key), keys.insert(key).inserted else {
                throw ResourceFidelityError.watchMismatch
            }
            guard key.count <= remaining else { throw FilesystemError.limitExceeded }
            remaining -= key.count
        }
        self.uris = uris; self.catalogChanges = catalogChanges; self.keys = keys
    }
    /// Whether an acknowledged filter is exactly this plan, in any order.
    public func matches(uris: [String], catalogChanges: Bool) -> Bool {
        guard self.catalogChanges == catalogChanges, uris.count == keys.count else { return false }
        let offered = Set(uris.map { Data($0.utf8) })
        return offered == keys
    }
    fileprivate func contains(_ uri: String) -> Bool { keys.contains(Data(uri.utf8)) }
}

/// Single stream lifetime. Cache lifetimes are available only after exact
/// acknowledgement. Once ended, this authority cannot be reopened.
/// The owner MUST invalidate pending/ready entries and retire the mount on
/// catalog change, stream failure, completion, or authorization change.
public actor ResourceWatch {
    private enum State { case awaiting, live, ended }
    private var state = State.awaiting
    private var claimed = false
    private let plan: ResourceWatchPlan
    private let representation: ResourceRepresentation
    /// Creates a watch awaiting its acknowledgement.
    public init(plan: ResourceWatchPlan, representation: ResourceRepresentation = .exactSingle) {
        self.plan = plan; self.representation = representation
    }
    /// Exactly one SDK listen exchange per watch instance.
    public func claim() throws {
        guard state == .awaiting, !claimed else { throw ResourceFidelityError.watchEnded }
        claimed = true
    }
    /// Records the server's acknowledgement. The watch becomes live only if
    /// the acknowledged filter is exactly the plan; otherwise it ends.
    public func acknowledge(uris: [String], catalogChanges: Bool) throws {
        guard state == .awaiting else { state = .ended; throw ResourceFidelityError.watchEnded }
        guard plan.matches(uris: uris, catalogChanges: catalogChanges) else {
            state = .ended; throw ResourceFidelityError.watchMismatch
        }
        state = .live
    }
    /// Admits an update event and returns the change to apply. An event
    /// before the acknowledgement or outside the plan ends the watch.
    public func updated(_ uri: String) throws -> ResourceChange {
        guard state == .live else { state = .ended; throw ResourceFidelityError.watchNotAcknowledged }
        guard plan.contains(uri) else { state = .ended; throw ResourceFidelityError.unexpectedEvent }
        // Documents can depend on multiple returned URIs. Invalidate all rather
        // than assume only the requested URI participates in the snapshot.
        return representation != .exactSingle ? .invalidateAll : .updated(uri)
    }
    /// Admits a catalog change, which ends the watch.
    public func catalogChanged() throws -> ResourceChange {
        guard state == .live, plan.catalogChanges else { state = .ended; throw ResourceFidelityError.unexpectedEvent }
        state = .ended; return .catalogChanged
    }
    /// Ends the watch for good.
    public func end() { state = .ended }
    /// Called only with a positive, already validated TTL, safely converted by
    /// the SDK owner. No cross-mount reuse even for a wire "public" hint.
    /// Multi-part documents are deliberately uncached until dependency tracking
    /// and complete envelope semantics are admitted.
    /// Capture before the provider exchange, not only after it completes. A
    /// read started before acknowledgement cannot become cacheable later.
    public func permitsCache(uri: String) -> Bool {
        state == .live && representation == .exactSingle && plan.contains(uri)
    }
    /// The cache lifetime for a snapshot of `uri`: the shortest of the
    /// server's TTL, `maximumTTL` and 30 seconds, or `nil` when the live watch
    /// does not cover it.
    public func lifetime(uri: String, validatedTTL: Duration?, maximumTTL: Duration) -> Duration? {
        guard permitsCache(uri: uri),
              let ttl = validatedTTL, ttl > .zero, maximumTTL > .zero else { return nil }
        return min(ttl, maximumTTL, .seconds(30))
    }
}
