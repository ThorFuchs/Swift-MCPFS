// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import MCPFilesystemHost

@Test func p03DCLIResourceFeaturesArePerServer() throws {
    let plan = try MountPlan.parse(["/tmp/mcp", "--server", "a", "http://127.0.0.1:8000/mcp", "--resources",
        "--watch-resource", "resource://a/é", "--watch-resource", "resource://a/e\u{301}", "--cache-ms", "2000",
        "--bind-template", "resource://a/{id}", "resource://a/a%20b", "id", "a b", "--watch-catalog",
        "--server", "b", "http://127.0.0.1:8001/mcp", "--skills", "--dynamic-skills"])
    let a = plan.servers[0].resourceFeatures, b = plan.servers[1].resourceFeatures
    #expect(a.watchURIs.map { Data($0.utf8) }.count == 2)
    #expect(Set(a.watchURIs.map { Data($0.utf8) }).count == 2)
    #expect(a.cacheMilliseconds == 2000 && a.watchCatalog && a.bindings.count == 1 && !a.dynamicSkills)
    #expect(a.bindings[0].value == "a b" && a.bindings[0].uri == "resource://a/a%20b")
    #expect(b.dynamicSkills && b.watchURIs.isEmpty && b.cacheMilliseconds == nil)
}

@Test(arguments: [
    ["--resource-envelope"],
    ["--resources", "--resource-envelope", "--resource-contents"],
    ["--resources", "--cache-ms", "1"],
    ["--resources", "--watch-resource", "resource://a/x", "--cache-ms", "0"],
    ["--resources", "--watch-resource", "resource://a/x", "--cache-ms", "30001"],
    ["--resources", "--watch-resource", "resource://a/x", "--cache-ms", "-1"],
    ["--resources", "--watch-resource", "resource://a/x", "--watch-resource", "resource://a/x"],
    ["--resources", "--resource-envelope", "--watch-resource", "resource://a/x", "--cache-ms", "1"],
    ["--dynamic-skills"], ["--watch-catalog"],
    ["--resources", "--bind-template", "resource://a/{id}", "resource://a/x", "id"],
    ["--resources", "--bind-template", "resource://a/{id}", "resource://a/x", "id", "x",
     "--bind-template", "resource://a/{id}", "resource://a/x", "id", "x"]
]) func p03DCLIRejectsUnadmittedFeatures(options: [String]) throws {
    #expect(throws: PlanError.invalidResourcePolicy) {
        try MountPlan.parse(["http://127.0.0.1:8000/mcp", "/tmp/mcp"] + options)
    }
}

@Test func p03DDefaultAndStdioIsolation() throws {
    let base = try MountPlan.parse(["http://127.0.0.1:8000/mcp", "/tmp/mcp", "--resources"])
    #expect(base.servers[0].resourceFeatures.isDefault)
    #expect(throws: PlanError.invalidResourcePolicy) {
        try MountPlan.parse(["stdio://", "/tmp/mcp", "--skills", "--dynamic-skills", "--", "/bin/echo"])
    }
    let envelope = try MountPlan.parse(["https://example.test/mcp", "/tmp/mcp", "--resources", "--resource-envelope"])
    #expect(envelope.servers[0].resourceFeatures.representation == .validatedEnvelope)
}
