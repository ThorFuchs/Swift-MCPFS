// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import MCPFilesystem

/// Consumer-local deterministic contract tests. No network or wall-clock sleeps.
/// A separate public SDK and physical matrix owns the actual stream witnesses.
@Suite struct RCWatchLifetimeTests {
    private static let uri = "resource://demo/text"
    private static let other = "resource://demo/other"
    private static func plan(_ uris: [String] = [uri], catalog: Bool = false) throws -> ResourceWatchPlan {
        try ResourceWatchPlan(uris: uris, catalogChanges: catalog, allowed: Set(uris.map { Data($0.utf8) }))
    }
    private static func live(_ representation: ResourceRepresentation = .exactSingle, catalog: Bool = false) async throws -> ResourceWatch {
        let watch = ResourceWatch(plan: try plan(catalog: catalog), representation: representation)
        try await watch.claim()
        try await watch.acknowledge(uris: [uri], catalogChanges: catalog)
        return watch
    }
    private static func key(_ uri: String = uri, mount: String = "generation-a") -> SnapshotCache.Key {
        .init(mount: mount, kind: .resource, uri: Data(uri.utf8))
    }
    @Test func exactAckIsByteExactNotCanonicalEquivalence() async throws {
        let composed = "resource://demo/é", decomposed = "resource://demo/e\u{301}"
        let watch = ResourceWatch(plan: try Self.plan([composed]))
        try await watch.claim()
        await #expect(throws: ResourceFidelityError.watchMismatch) {
            try await watch.acknowledge(uris: [decomposed], catalogChanges: false)
        }
        #expect(!(await watch.permitsCache(uri: composed)))
        await #expect(throws: ResourceFidelityError.watchEnded) {
            try await watch.acknowledge(uris: [composed], catalogChanges: false)
        }
    }
    @Test func duplicateClaimDoesNotStartSecondLifetime() async throws {
        let watch = ResourceWatch(plan: try Self.plan())
        try await watch.claim()
        await #expect(throws: ResourceFidelityError.watchEnded) { try await watch.claim() }
        #expect(!(await watch.permitsCache(uri: Self.uri)))
        // The rejected second claimant cannot terminate the admitted first one.
        try await watch.acknowledge(uris: [Self.uri], catalogChanges: false)
        #expect(await watch.permitsCache(uri: Self.uri))
        await #expect(throws: ResourceFidelityError.watchEnded) { try await watch.claim() }
        #expect(await watch.permitsCache(uri: Self.uri))
    }
    @Test func duplicateAckRevokesCacheAuthorityPermanently() async throws {
        let watch = try await Self.live()
        await #expect(throws: ResourceFidelityError.watchEnded) {
            try await watch.acknowledge(uris: [Self.uri], catalogChanges: false)
        }
        #expect(!(await watch.permitsCache(uri: Self.uri)))
        await #expect(throws: ResourceFidelityError.watchEnded) { try await watch.claim() }
    }
    @Test func lateAckAfterEndCannotReanimate() async throws {
        let watch = ResourceWatch(plan: try Self.plan())
        try await watch.claim(); await watch.end(); await watch.end()
        await #expect(throws: ResourceFidelityError.watchEnded) {
            try await watch.acknowledge(uris: [Self.uri], catalogChanges: false)
        }
        #expect(await watch.lifetime(uri: Self.uri, validatedTTL: .seconds(10), maximumTTL: .seconds(10)) == nil)
    }
    @Test func invalidEventBeforeAckPermanentlyEndsAuthority() async throws {
        let watch = ResourceWatch(plan: try Self.plan())
        try await watch.claim()
        await #expect(throws: ResourceFidelityError.watchNotAcknowledged) { _ = try await watch.updated(Self.uri) }
        await #expect(throws: ResourceFidelityError.watchEnded) {
            try await watch.acknowledge(uris: [Self.uri], catalogChanges: false)
        }
    }
    @Test func cacheExpiryDoesNotConsumeWatchAuthority() async throws {
        let watch = try await Self.live(), k = Self.key(), now = ContinuousClock.now
        var cache = SnapshotCache(policy: try .init())
        let lifetime = await watch.lifetime(uri: Self.uri, validatedTTL: .seconds(10), maximumTTL: .seconds(2))
        #expect(lifetime == .seconds(2))
        let first = cache.begin(k)
        cache.finish(k, ticket: first, bytes: Data([1]), lifetime: lifetime, now: now)
        #expect(cache.lookup(k, now: now.advanced(by: .seconds(1))) == Data([1]))
        #expect(cache.lookup(k, now: now.advanced(by: .seconds(2))) == nil)
        #expect(await watch.permitsCache(uri: Self.uri))
        #expect(try await watch.updated(Self.uri) == .updated(Self.uri))
        let second = cache.begin(k)
        cache.finish(k, ticket: second, bytes: Data([2]), lifetime: lifetime, now: now.advanced(by: .seconds(60)))
        #expect(cache.lookup(k, now: now.advanced(by: .seconds(60))) == Data([2]))
        // Clock advancement models cache age only; it is not transport uptime.
    }
    @Test func cacheDeadlineIsAbsoluteNotRefreshedByPublication() throws {
        let receipt = ContinuousClock.now, k = Self.key()
        let snapshot = ResourceSnapshot(bytes: Data([1]), cacheDeadline: receipt.advanced(by: .milliseconds(100)))
        let published = receipt.advanced(by: .milliseconds(90))
        var cache = SnapshotCache(policy: try .init())
        let t = cache.begin(k)
        cache.finish(k, ticket: t, bytes: snapshot.bytes, lifetime: snapshot.remainingLifetime(at: published), now: published)
        #expect(cache.lookup(k, now: receipt.advanced(by: .milliseconds(99))) == Data([1]))
        #expect(cache.lookup(k, now: receipt.advanced(by: .milliseconds(100))) == nil)
        #expect(snapshot.remainingLifetime(at: receipt.advanced(by: .seconds(1))) == nil)
    }
    @Test func zeroNegativeAndMissingTTLDoNotEndWatch() async throws {
        let watch = try await Self.live()
        for ttl in [nil, Duration.zero, .seconds(-1)] {
            #expect(await watch.lifetime(uri: Self.uri, validatedTTL: ttl, maximumTTL: .seconds(30)) == nil)
            #expect(await watch.permitsCache(uri: Self.uri))
        }
        #expect(await watch.lifetime(uri: Self.uri, validatedTTL: .seconds(60), maximumTTL: .seconds(60)) == .seconds(30))
    }
    @Test func detachedTicketCannotRemoveLaterReadyValue() throws {
        let k = Self.key(), now = ContinuousClock.now
        var cache = SnapshotCache(policy: try .init())
        let old = cache.begin(k)
        cache.invalidate(mount: k.mount, uri: k.uri)
        let fresh = cache.begin(k)
        cache.finish(k, ticket: fresh, bytes: Data([2]), lifetime: .seconds(10), now: now)
        cache.finish(k, ticket: old, bytes: Data([1]), lifetime: .seconds(10), now: now)
        cache.abandon(k, ticket: old)
        #expect(cache.lookup(k, now: now) == Data([2]))
    }
    @Test func retiredLedgerCannotPublishPendingEntriesIntoNewGeneration() throws {
        let now = ContinuousClock.now, oldKey = Self.key(), otherKey = Self.key(Self.other), newKey = Self.key(mount: "generation-b")
        var cache = SnapshotCache(policy: try .init())
        let old = cache.begin(oldKey), other = cache.begin(otherKey), new = cache.begin(newKey)
        cache.invalidate(mount: oldKey.mount)
        cache.finish(oldKey, ticket: old, bytes: Data([1]), lifetime: .seconds(30), now: now)
        cache.finish(otherKey, ticket: other, bytes: Data([2]), lifetime: .seconds(30), now: now)
        cache.finish(newKey, ticket: new, bytes: Data([3]), lifetime: .seconds(30), now: now)
        #expect(cache.lookup(oldKey, now: now) == nil)
        #expect(cache.lookup(otherKey, now: now) == nil)
        #expect(cache.lookup(newKey, now: now) == Data([3]))
    }
    @Test func catalogChangeAndForeignResourceDoNotShareRetiredAuthority() async throws {
        let catalog = try await Self.live(catalog: true)
        #expect(try await catalog.catalogChanged() == .catalogChanged)
        #expect(!(await catalog.permitsCache(uri: Self.uri)))
        await #expect(throws: ResourceFidelityError.watchEnded) { try await catalog.claim() }
        let fresh = try await Self.live()
        await #expect(throws: ResourceFidelityError.unexpectedEvent) { _ = try await fresh.updated(Self.other) }
        #expect(!(await fresh.permitsCache(uri: Self.uri)))
    }
    @Test func multipartAndEnvelopeStayUncachedEvenWithValidAck() async throws {
        for mode in [ResourceRepresentation.orderedContents, .validatedEnvelope] {
            let watch = try await Self.live(mode)
            #expect(await watch.lifetime(uri: Self.uri, validatedTTL: .seconds(30), maximumTTL: .seconds(30)) == nil)
            #expect(try await watch.updated(Self.uri) == .invalidateAll)
        }
    }
}
