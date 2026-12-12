// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import MCPFilesystem

@Test func cursorBytesAndCycles() throws {
    var budget = try CatalogDiscoveryBudget(maximumPages: 8, maximumEntries: 4, maximumBytes: 32)
    budget.beginListing(); try budget.beginPage()
    #expect(try budget.continuation("") == "")
    #expect(try budget.continuation("\u{e9}")?.utf8.elementsEqual("\u{e9}".utf8) == true)
    #expect(try budget.continuation("e\u{301}")?.utf8.elementsEqual("e\u{301}".utf8) == true)
    #expect(throws: FilesystemError.invalidCatalog) { try budget.continuation("") }
    #expect(throws: FilesystemError.invalidCatalog) { try budget.continuation("\u{e9}") }
    budget.beginListing()
    #expect(try budget.continuation("") == "")
    #expect(try budget.continuation(nil) == nil)
}

@Test func admissionIsAtomicAndExact() throws {
    var budget = try CatalogDiscoveryBudget(maximumPages: 2, maximumEntries: 3, maximumBytes: 7)
    try budget.beginPage(); budget.beginListing(); try budget.beginPage()
    #expect(throws: FilesystemError.limitExceeded) { try budget.beginPage() }
    try budget.admit(.tool, key: "\u{e9}")
    #expect(throws: FilesystemError.duplicateIdentity) { try budget.admit(.tool, key: "\u{e9}") }
    try budget.admit(.tool, key: "e\u{301}")
    #expect(throws: FilesystemError.limitExceeded) { try budget.admit(.resource, key: "x", metadataBytes: Int.max) }
    try budget.admit(.resource, key: "x", metadataBytes: 1)
    #expect(throws: FilesystemError.limitExceeded) { try budget.admit(.skill, key: "x") }
    #expect(throws: FilesystemError.limitExceeded) { try budget.charge(1) }
}

@Test func cursorChargeSurvivesListingReset() throws {
    var budget = try CatalogDiscoveryBudget(maximumPages: 4, maximumEntries: 4, maximumBytes: 3)
    budget.beginListing(); _ = try budget.continuation("ab")
    budget.beginListing()
    #expect(throws: FilesystemError.limitExceeded) { try budget.continuation("ab") }
    _ = try budget.continuation("x")
    #expect(throws: FilesystemError.limitExceeded) { try budget.charge(1) }
}

private actor SkillBackend: FilesystemBackend {
    var resourceReads = 0, skillReads = 0
    func readResource(uri: String) async throws -> Data { resourceReads += 1; return Data("unverified".utf8) }
    func readSkill(uri: String) async throws -> Data { skillReads += 1; return Data("verified".utf8) }
    func callTool(name: String, arguments: Data) async throws -> ToolOutput { throw FilesystemError.denied }
}
private struct UnverifiedBackend: FilesystemBackend {
    func readResource(uri: String) async throws -> Data { Data("unverified".utf8) }
    func callTool(name: String, arguments: Data) async throws -> ToolOutput { throw FilesystemError.denied }
}

@Test func skillsDoNotFallThroughToResources() async throws {
    let b = SkillBackend(), uri = "skill://demo/SKILL.md"
    let fs = try VirtualFilesystem(mounts: [.init(name: "demo", backend: b, items: [.init(kind: .skill, key: uri)])])
    let skill = try #require(try await fs.list("/demo/skills").first)
    #expect(skill.kind == .skill)
    let h = try await fs.open(skill.path)
    #expect(try await fs.read(h, offset: 0, count: 100) == Data("verified".utf8))
    #expect(await b.resourceReads == 0)
    #expect(await b.skillReads == 1)
    await #expect(throws: FilesystemError.notTool) { try await fs.invoke(skill.path, arguments: Data()) }
    let denied = try VirtualFilesystem(mounts: [.init(name: "demo", backend: UnverifiedBackend(), items: [.init(kind: .skill, key: uri)])])
    await #expect(throws: FilesystemError.denied) { try await denied.open(skill.path) }
}
