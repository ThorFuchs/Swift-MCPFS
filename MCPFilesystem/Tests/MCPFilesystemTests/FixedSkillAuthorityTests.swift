// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import MCPFilesystem

private let outer = "skill://demo/SKILL.md", inner = "skill://demo/inner/SKILL.md", support = "skill://demo/inner/data.bin"
private func claim(_ uri: String, size: Int = 1, hex: String = "a") -> FixedSkillFile {
    .init(uri: uri, digest: "sha256:" + String(repeating: hex, count: 64), size: size)
}
private func ledger(_ entries: Int = 10) throws -> CatalogDiscoveryBudget {
    try .init(maximumPages: 8, maximumEntries: entries, maximumBytes: 16_384)
}

@Test func sharedSkillAuthorityIsDeepestAndOrderIndependent() throws {
    for reversed in [false, true] {
        var authority = FixedSkillAuthority(), budget = try ledger()
        let a = (outer, [claim(outer), claim(inner), claim(support)])
        let b = (inner, [claim(inner), claim(support)])
        for (root, files) in reversed ? [b, a] : [a, b] {
            try authority.register(root: root, files: files, maximumFileBytes: 8, budget: &budget)
        }
        try authority.validateNestedCompleteness()
        #expect(authority.selections.count == 3)
        #expect(authority.selections[Data(inner.utf8)]?.root == inner)
        #expect(authority.selections[Data(support.utf8)]?.root == inner)
        #expect(authority.selections[Data(outer.utf8)]?.root == outer)
    }
}

@Test func sharedSkillConflictsAreAtomicAndCountEveryClaim() throws {
    var authority = FixedSkillAuthority(), budget = try ledger(5)
    try authority.register(root: outer, files: [claim(outer), claim(inner), claim(support)], maximumFileBytes: 8, budget: &budget)
    for conflicting in [claim(support, size: 2), claim(support, hex: "b")] {
        #expect(throws: SkillAuthorityError.conflictingFile) {
            try authority.register(root: inner, files: [claim(inner), conflicting], maximumFileBytes: 8, budget: &budget)
        }
        #expect(authority.selections[Data(inner.utf8)]?.root == outer)
    }
    try authority.register(root: inner, files: [claim(inner), claim(support)], maximumFileBytes: 8, budget: &budget)
    #expect(throws: FilesystemError.limitExceeded) { try budget.admit(.resource, key: "other") }
    #expect(throws: SkillAuthorityError.duplicateManifest) {
        try authority.register(root: inner, files: [claim(inner)], maximumFileBytes: 8, budget: &budget)
    }
}

@Test func fixedSkillManifestRequiresContainedValidCompleteClaims() throws {
    for invalid in [[claim(support)], [claim(outer), claim("skill://demo/../bad")],
                    [claim(outer), claim("skill://other/x")], [claim(outer), claim(outer)],
                    [claim(outer, hex: "G")], [claim(outer, size: -1)]] {
        var authority = FixedSkillAuthority(), budget = try ledger()
        #expect(throws: SkillAuthorityError.invalidManifest) {
            try authority.register(root: outer, files: invalid, maximumFileBytes: 8, budget: &budget)
        }
        #expect(authority.selections.isEmpty)
    }
    var authority = FixedSkillAuthority(), budget = try ledger()
    try authority.register(root: outer, files: [claim(outer), claim(inner)], maximumFileBytes: 8, budget: &budget)
    try authority.register(root: inner, files: [claim(inner), claim(support)], maximumFileBytes: 8, budget: &budget)
    #expect(throws: SkillAuthorityError.incompleteNestedManifest) { try authority.validateNestedCompleteness() }
}
