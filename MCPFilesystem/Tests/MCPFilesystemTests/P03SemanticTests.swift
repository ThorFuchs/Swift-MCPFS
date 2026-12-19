// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import MCPFilesystem

private func keys(_ uris: String...) -> Set<Data> { Set(uris.map { Data($0.utf8) }) }
private let uri = "file:///a", other = "file:///b"
private func text(_ uri: String, _ text: String = "x") -> ResourceContentPart {
    .init(uri: uri, mimeType: "text/plain", payload: .text(text))
}

@Test func p03ExactSingleRegression() throws {
    let p = ResourceContentPart(uri: uri, payload: .blob(Data([0,255,1])))
    try ResourceFidelity.admit(requested: uri, allowed: keys(uri), parts: [p], representation: .exactSingle, maximumBytes: 3)
    #expect(p.payload.bytes == Data([0,255,1]))
    try ResourceFidelity.admit(requested: uri, allowed: keys(uri), parts: [text(uri, "é")], representation: .exactSingle, maximumBytes: 2)
}

@Test(arguments: [0,1,2]) func p03ExactSingleRejectsAmbiguity(_ choice: Int) {
    let parts: [ResourceContentPart] = switch choice { case 0: []; case 1: [text(other)]; default: [text(uri),text(uri)] }
    #expect(throws: ResourceFidelityError.ambiguousContents) {
        try ResourceFidelity.admit(requested: uri, allowed: keys(uri,other), parts: parts, representation: .exactSingle, maximumBytes: 100)
    }
}

@Test func p03DocumentPreservesOrderAndRepeatedIdentity() throws {
    let parts = [text(uri,"first"), ResourceContentPart(uri: other, mimeType: "application/octet-stream", payload: .blob(Data([0,255]))), text(uri,"last")]
    try ResourceFidelity.admit(requested: uri, allowed: keys(uri,other), parts: parts, representation: .orderedContents, maximumBytes: 256)
    #expect(parts.map(\.uri) == [uri,other,uri]); #expect(parts.map { $0.payload.bytes } == [Data("first".utf8),Data([0,255]),Data("last".utf8)])
    try ResourceFidelity.admit(requested: uri, allowed: keys(uri), parts: [], representation: .orderedContents, maximumBytes: 100)
}

@Test(arguments: ["file:///foreign", "skill://x/SKILL.md", "SKiLL://x/SKILL.md", "file:///e\u{301}"]) func p03DocumentRejectsUnadmittedPart(_ foreign: String) {
    let allowed = foreign.lowercased().hasPrefix("skill:") ? keys(uri,foreign) : keys(uri,"file:///é")
    #expect(throws: ResourceFidelityError.unadmittedURI) {
        try ResourceFidelity.admit(requested: uri, allowed: allowed, parts: [text(foreign)], representation: .orderedContents, maximumBytes: 200)
    }
}

@Test func p03DocumentBudgetIncludesMetadata() {
    #expect(throws: FilesystemError.limitExceeded) {
        try ResourceFidelity.admit(requested: uri, allowed: keys(uri), parts: [text(uri)], representation: .orderedContents, maximumBytes: 10)
    }
    #expect(throws: FilesystemError.limitExceeded) {
        try ResourceFidelity.admit(requested: uri, allowed: keys(uri), parts: [text(uri),text(uri)], representation: .orderedContents, maximumBytes: 1000, maximumParts: 1)
    }
}

@Test(arguments: [("a b", "a%20b"),("é","%C3%A9"),("e\u{301}","e%CC%81"),("x/y%z","x%2Fy%25z"),("a-._~9","a-._~9")]) func p03ConcreteBinding(_ pair: (String,String)) throws {
    let binding = try ConcreteResourceGrant(template: "file:///items/{id}/data", arguments: ["id":pair.0], uri: "file:///items/" + pair.1 + "/data")
    #expect(binding.uri.utf8.elementsEqual(("file:///items/" + pair.1 + "/data").utf8))
}

@Test(arguments: ["file:///items/{+id}", "file://{id}/x", "file:///items/{id*}", "file:///items/{id}?q=x", "file:///items/x{id}", "file:///../{id}", "relative/{id}"]) func p03TemplateProfileRejectsUnsupported(_ template: String) {
    #expect(throws: ResourceFidelityError.unsupportedTemplate) {
        _ = try ConcreteResourceGrant(template: template, arguments: ["id":"a"], uri: "file:///items/a")
    }
}

@Test(arguments: [".","..","","\0","b"]) func p03BindingRejectsMismatch(_ value: String) {
    #expect(throws: ResourceFidelityError.invalidBinding) {
        _ = try ConcreteResourceGrant(template: "file:///items/{id}", arguments: ["id":value], uri: "file:///items/a")
    }
}

@Test func p03TemplateBudgetSeparateIdentityAndSharedLimits() throws {
    var b = try CatalogDiscoveryBudget(maximumPages: 2, maximumEntries: 2, maximumBytes: 30)
    try b.admitTemplate("same")
    try b.admit(.resource,key:"same")
    #expect(throws: FilesystemError.duplicateIdentity) { try b.admitTemplate("same") }
    #expect(throws: FilesystemError.limitExceeded) { try b.admitTemplate("another") }
}

@Test func p03WatchAcknowledgementAndLifetime() async throws {
    let plan = try ResourceWatchPlan(uris: [uri,other], catalogChanges: true, allowed: keys(uri,other))
    let watch = ResourceWatch(plan: plan)
    #expect(await watch.lifetime(uri:uri,validatedTTL:.seconds(20),maximumTTL:.seconds(5)) == nil)
    try await watch.acknowledge(uris:[other,uri],catalogChanges:true)
    #expect(await watch.lifetime(uri:uri,validatedTTL:.seconds(100),maximumTTL:.seconds(50)) == .seconds(30))
    #expect(await watch.lifetime(uri:uri,validatedTTL:.zero,maximumTTL:.seconds(5)) == nil)
    #expect(await watch.lifetime(uri:"unknown",validatedTTL:.seconds(1),maximumTTL:.seconds(5)) == nil)
    #expect(try await watch.updated(uri) == .updated(uri))
    #expect(try await watch.catalogChanged() == .catalogChanged)
    #expect(await watch.lifetime(uri:uri,validatedTTL:.seconds(1),maximumTTL:.seconds(5)) == nil)
    await #expect(throws: ResourceFidelityError.watchEnded) { try await watch.acknowledge(uris:[uri,other],catalogChanges:true) }
}

@Test func p03WatchPartialAndDuplicateAckFailClosed() async throws {
    let p = try ResourceWatchPlan(uris:[uri,other],catalogChanges:true,allowed:keys(uri,other))
    let watch = ResourceWatch(plan:p)
    await #expect(throws: ResourceFidelityError.watchMismatch) { try await watch.acknowledge(uris:[uri,uri],catalogChanges:true) }
    #expect(await watch.lifetime(uri:uri,validatedTTL:.seconds(1),maximumTTL:.seconds(5)) == nil)
    let fresh = ResourceWatch(plan:p)
    await #expect(throws: ResourceFidelityError.watchMismatch) { try await fresh.acknowledge(uris:[uri,other],catalogChanges:false) }
}

@Test func p03DocumentWatchNeverCachesAndInvalidatesAll() async throws {
    let p = try ResourceWatchPlan(uris:[uri],catalogChanges:false,allowed:keys(uri))
    let watch = ResourceWatch(plan:p,representation:.orderedContents)
    try await watch.acknowledge(uris:[uri],catalogChanges:false)
    #expect(await watch.lifetime(uri:uri,validatedTTL:.seconds(10),maximumTTL:.seconds(5)) == nil)
    #expect(try await watch.updated(uri) == .invalidateAll)
    await #expect(throws: ResourceFidelityError.unexpectedEvent) { _ = try await watch.updated(other) }
}

@Test func p03PendingFillCannotRepublishAfterWatchInvalidation() async throws {
    let p = try ResourceWatchPlan(uris:[uri],catalogChanges:false,allowed:keys(uri))
    let watch = ResourceWatch(plan:p)
    try await watch.acknowledge(uris:[uri],catalogChanges:false)
    var ledger = SnapshotCache(policy:try .init())
    let k = SnapshotCache.Key(mount:"one",kind:.resource,uri:Data(uri.utf8))
    let t = ledger.begin(k), now = ContinuousClock.now
    let oldLifetime = await watch.lifetime(uri:uri,validatedTTL:.seconds(5),maximumTTL:.seconds(5))
    #expect(try await watch.updated(uri) == .updated(uri))
    ledger.invalidate(mount:"one",uri:Data(uri.utf8))
    ledger.finish(k,ticket:t,bytes:Data([1]),lifetime:oldLifetime,now:now)
    #expect(ledger.lookup(k,now:now) == nil)
    let next = ledger.begin(k)
    ledger.finish(k,ticket:next,bytes:Data([2]),lifetime:.seconds(1),now:now)
    let immutable = ledger.lookup(k,now:now)
    ledger.invalidate(mount:"one")
    #expect(immutable == Data([2])); #expect(ledger.lookup(k,now:now) == nil)
}

private let root = "skill://example/SKILL.md", dir = "skill://example"
private func child(_ uri: String, _ mime: String? = nil) -> DynamicSkillChild { .init(uri:uri,mimeType:mime) }

@Test func p03DynamicPagesAndNestedDirectories() throws {
    let origin = UUID()
    var graph = try DynamicSkillDirectory(root:root,origin:origin)
    #expect(graph.nextDirectory == dir)
    try graph.admit(directory:dir,cursor:nil,children:[child(root)],nextCursor:"")
    #expect(graph.nextCursor == "")
    #expect(throws: ResourceFidelityError.invalidDynamicDirectory) { _ = try graph.finish() }
    try graph.admit(directory:dir,cursor:"",children:[child(dir+"/refs","inode/directory")],nextCursor:nil)
    #expect(graph.nextDirectory == dir+"/refs")
    try graph.admit(directory:dir+"/refs",cursor:nil,children:[child(dir+"/refs/a")],nextCursor:nil)
    #expect(try graph.finish() == [root,dir+"/refs/a"]); #expect(graph.origin == origin)
}

@Test(arguments:["skill://other/a","skill://example/../x","skill://example/a/b","skill://example/%2e%2e","skill://example/a?x","skill://example/a\\b","skill://example"]) func p03DynamicRejectsEscapingOrAliasing(_ bad: String) throws {
    var graph = try DynamicSkillDirectory(root:root,origin:UUID())
    #expect(throws: ResourceFidelityError.invalidDynamicDirectory) {
        try graph.admit(directory:dir,cursor:nil,children:[child(root),child(bad)],nextCursor:nil)
    }
    // The failed page did not publish its first valid child.
    try graph.admit(directory:dir,cursor:nil,children:[child(root)],nextCursor:nil)
    #expect(try graph.finish() == [root])
}

@Test func p03DynamicDuplicateCursorAndFixedConflict() throws {
    #expect(throws: ResourceFidelityError.conflictingSkillAuthority) {
        _ = try DynamicSkillDirectory(root:root,origin:UUID(),fixedKeys:keys(dir+"/fixed"))
    }
    var graph = try DynamicSkillDirectory(root:root,origin:UUID())
    try graph.admit(directory:dir,cursor:nil,children:[child(root)],nextCursor:"c")
    #expect(throws: ResourceFidelityError.invalidDynamicDirectory) { try graph.admit(directory:dir,cursor:"c",children:[],nextCursor:"c") }
    #expect(throws: ResourceFidelityError.invalidDynamicDirectory) { try graph.admit(directory:dir,cursor:"c",children:[child(root)],nextCursor:nil) }
    try graph.admit(directory:dir,cursor:"c",children:[],nextCursor:nil)
    #expect(try graph.finish() == [root])
}

@Test func p03DynamicLimitsAndMissingRoot() throws {
    var graph = try DynamicSkillDirectory(root:root,origin:UUID(),maximumFiles:1,maximumEntries:2)
    #expect(throws: FilesystemError.limitExceeded) {
        try graph.admit(directory:dir,cursor:nil,children:[child(root),child(dir+"/a")],nextCursor:nil)
    }
    try graph.admit(directory:dir,cursor:nil,children:[child(dir+"/a")],nextCursor:nil)
    #expect(throws: ResourceFidelityError.invalidDynamicDirectory) { _ = try graph.finish() }
}

@Test func p03WatchClaimIsSingleUse() async throws {
    let p = try ResourceWatchPlan(uris:[uri],catalogChanges:false,allowed:keys(uri))
    let watch = ResourceWatch(plan:p)
    try await watch.claim()
    await #expect(throws: ResourceFidelityError.watchEnded) { try await watch.claim() }
    await watch.end()
    await #expect(throws: ResourceFidelityError.watchEnded) { try await watch.claim() }
}

@Test func p03RegistryCannotCrossOriginsOrOverlap() throws {
    let id = UUID()
    var tree = try DynamicSkillDirectory(root:root,origin:id)
    try tree.admit(directory:dir,cursor:nil,children:[child(root)],nextCursor:nil)
    var foreign = DynamicSkillRegistry(origin:UUID())
    var budget = try CatalogDiscoveryBudget(maximumPages:10,maximumEntries:10,maximumBytes:1000)
    #expect(throws: ResourceFidelityError.conflictingSkillAuthority) { try foreign.register(tree,budget:&budget) }
    #expect(foreign.files.isEmpty)
    var own = DynamicSkillRegistry(origin:id)
    try own.register(tree,budget:&budget)
    #expect(own.files[Data(root.utf8)] == root)
    #expect(throws: ResourceFidelityError.conflictingSkillAuthority) { try own.register(tree,budget:&budget) }
    let nestedRoot = dir + "/child/SKILL.md"
    var nested = try DynamicSkillDirectory(root:nestedRoot,origin:id)
    try nested.admit(directory:dir+"/child",cursor:nil,children:[child(nestedRoot)],nextCursor:nil)
    #expect(throws: ResourceFidelityError.conflictingSkillAuthority) { try own.register(nested,budget:&budget) }
    #expect(own.files.count == 1)
}

@Test func p03DynamicTraversalSharesGlobalBudgetAtomically() throws {
    let id = UUID()
    var tree = try DynamicSkillDirectory(root:root,origin:id)
    try tree.admit(directory:dir,cursor:nil,children:[child(root), DynamicSkillChild(uri: dir+"/sub", mimeType: "inode/directory")],nextCursor:"cursor")
    try tree.admit(directory:dir,cursor:"cursor",children:[],nextCursor:nil)
    try tree.admit(directory:dir+"/sub",cursor:nil,children:[],nextCursor:nil)
    var registry = DynamicSkillRegistry(origin:id)
    var pageLimited = try CatalogDiscoveryBudget(maximumPages:2,maximumEntries:10,maximumBytes:1000)
    #expect(throws: FilesystemError.limitExceeded) { try registry.register(tree,budget:&pageLimited) }
    #expect(registry.files.isEmpty)
    try pageLimited.beginPage(); try pageLimited.beginPage() // no leaked charges
    var entryLimited = try CatalogDiscoveryBudget(maximumPages:3,maximumEntries:2,maximumBytes:1000)
    #expect(throws: FilesystemError.limitExceeded) { try registry.register(tree,budget:&entryLimited) }
    #expect(registry.files.isEmpty)
    var admitted = try CatalogDiscoveryBudget(maximumPages:3,maximumEntries:3,maximumBytes:1000)
    try registry.register(tree,budget:&admitted)
    #expect(registry.files.count == 1)
    #expect(throws: FilesystemError.limitExceeded) { try admitted.beginPage() }
    #expect(throws: FilesystemError.limitExceeded) { try admitted.admit(.resource,key:"more") }
}
