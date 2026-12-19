// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import MCPFilesystem

@Test func p03DReceiptDeadlineDoesNotExtendDuringPublication() throws {
    let received = ContinuousClock.now
    let snapshot = ResourceSnapshot(bytes: Data([1]), cacheDeadline: received.advanced(by: .milliseconds(100)))
    #expect(snapshot.remainingLifetime(at: received.advanced(by: .milliseconds(90))) == .milliseconds(10))
    #expect(snapshot.remainingLifetime(at: received.advanced(by: .milliseconds(100))) == nil)
    #expect(snapshot.remainingLifetime(at: received.advanced(by: .milliseconds(101))) == nil)
    let both = ResourceSnapshot(bytes: Data([2]), cacheLifetime: .milliseconds(5), cacheDeadline: received.advanced(by: .milliseconds(100)))
    #expect(both.remainingLifetime(at: received) == .milliseconds(5))
    let legacy = ResourceSnapshot(bytes: Data([3]), cacheLifetime: .seconds(1))
    #expect(legacy.remainingLifetime(at: received) == .seconds(1))
}

@Test func p03DWatchCachePermissionRequiresAckAndDiesWithAuthority() async throws {
    let uri = "resource://a/x"
    let plan = try ResourceWatchPlan(uris: [uri], catalogChanges: false, allowed: [Data(uri.utf8)])
    let watch = ResourceWatch(plan: plan)
    #expect(!(await watch.permitsCache(uri: uri)))
    try await watch.claim()
    try await watch.acknowledge(uris: [uri], catalogChanges: false)
    #expect(await watch.permitsCache(uri: uri))
    #expect(!(await watch.permitsCache(uri: "resource://a/y")))
    #expect(await watch.lifetime(uri: uri, validatedTTL: .seconds(40), maximumTTL: .seconds(5)) == .seconds(5))
    #expect(await watch.lifetime(uri: uri, validatedTTL: .zero, maximumTTL: .seconds(5)) == nil)
    await watch.end()
    #expect(!(await watch.permitsCache(uri: uri)))
    #expect(await watch.lifetime(uri: uri, validatedTTL: .seconds(1), maximumTTL: .seconds(5)) == nil)
}

@Test(arguments: [ResourceRepresentation.orderedContents, .validatedEnvelope])
func p03DDocumentNeverCachesAndInvalidatesWholeMount(mode: ResourceRepresentation) async throws {
    let uri = "resource://a/x"
    let plan = try ResourceWatchPlan(uris: [uri], catalogChanges: false, allowed: [Data(uri.utf8)])
    let watch = ResourceWatch(plan: plan, representation: mode)
    try await watch.claim()
    try await watch.acknowledge(uris: [uri], catalogChanges: false)
    #expect(!(await watch.permitsCache(uri: uri)))
    #expect(try await watch.updated(uri) == .invalidateAll)
}

@Test func p03DDynamicCannotExtendAnEnclosingFixedManifest() throws {
    #expect(throws: ResourceFidelityError.conflictingSkillAuthority) {
        try DynamicSkillDirectory(root: "skill://outer/inner/SKILL.md", origin: UUID(),
                                  fixedKeys: [Data("skill://outer/SKILL.md".utf8)])
    }
}
