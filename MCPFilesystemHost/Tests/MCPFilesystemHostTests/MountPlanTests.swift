// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import MCPFilesystemHost

@Test func defaultDenyAndRequiredOptions() throws {
    let p = try MountPlan.parse(["https://example.test/mcp", "/tmp/mcp"])
    let s = try #require(p.servers.first)
    #expect(!s.resources && !s.skills && !s.tools && !s.executableTools && s.allowedTools.isEmpty)
    #expect(MountPlan.requiredMountOptions == ["ro", "nosuid", "nodev", "default_permissions"])
}

@Test func namedServersHaveIndependentAuthority() throws {
    let p = try MountPlan.parse(["/tmp/mcp", "--server", "docs", "https://example.test/mcp", "--resources", "--bearer-token-env", "DOC_TOKEN", "--server", "local", "stdio://", "--tools", "--execute-tools", "--allow-tool", "run", "--command", "/bin/demo", "two words", "--literal"])
    #expect(p.servers.map(\.name) == ["docs", "local"])
    #expect(p.servers[0].allowedTools.isEmpty && p.servers[0].resources)
    #expect(p.servers[1].allowedTools == [Data("run".utf8)] && !p.servers[1].resources)
    guard case .http(_, let reference) = p.servers[0].endpoint else { Issue.record("expected HTTP"); return }
    #expect(reference == "DOC_TOKEN")
    guard case .stdio(let argv) = p.servers[1].endpoint else { Issue.record("expected STDIO"); return }
    #expect(argv == ["/bin/demo", "two words", "--literal"])
}

@Test func singleStdioUsesExactArgv() throws {
    let p = try MountPlan.parse(["stdio://", "/tmp/mcp", "--skills", "--", "/bin/demo", "", "$(not-a-shell)", "--server"])
    guard case .stdio(let argv) = p.servers[0].endpoint else { Issue.record("expected STDIO"); return }
    #expect(argv == ["/bin/demo", "", "$(not-a-shell)", "--server"])
}

@Test func exactUnicodeToolIdentity() throws {
    let names = ["\u{e9}", "e\u{301}"]
    let p = try MountPlan.parse(["https://example.test", "/tmp/mcp", "--tools", "--execute-tools", "--allow-tool", names[0], "--allow-tool", names[1]])
    #expect(p.servers[0].allowedTools == Set(names.map { Data($0.utf8) }))
    #expect(p.servers[0].allowedTools.count == 2)
}

@Test(arguments: [
    ["--execute-tools"], ["--tools", "--execute-tools"], ["--allow-tool", "run"],
    ["--tools", "--allow-tool", "run"], ["--tools", "--execute-tools", "--allow-tool", "--resources"],
]) func toolPolicyFailsClosed(options: [String]) {
    #expect(throws: PlanError.invalidToolPolicy) { try MountPlan.parse(["https://example.test", "/tmp/mcp"] + options) }
}

@Test(arguments: ["/", "relative", "/tmp/../mcp", "/tmp//mcp", "/tmp/mcp/", "/tmp/./mcp", "/tmp/\n"])
func invalidMountpoints(path: String) {
    #expect(throws: PlanError.invalidMountpoint) { try MountPlan.parse(["https://example.test", path]) }
}

@Test(arguments: ["ftp://example.test", "https://user:pass@example.test", "https://example.test?token=x", "https://example.test/#secret", "https://", "https://example.test:0", "https://example.test:65536", "https://example.test\\@other.test"])
func invalidEndpoints(endpoint: String) {
    #expect(throws: PlanError.invalidEndpoint) { try MountPlan.parse([endpoint, "/tmp/mcp"]) }
}

@Test func credentialReferencePolicy() {
    #expect(throws: PlanError.invalidCredentialReference) { try MountPlan.parse(["http://example.test", "/tmp/mcp", "--bearer-token-env", "TOKEN"]) }
    #expect(throws: PlanError.invalidCredentialReference) { try MountPlan.parse(["https://example.test", "/tmp/mcp", "--bearer-token-env", "TOKEN=value"]) }
    #expect(throws: PlanError.invalidCredentialReference) { try MountPlan.parse(["stdio://", "/tmp/mcp", "--bearer-token-env", "TOKEN", "--", "/bin/demo"]) }
}

@Test func rejectsDuplicateOrUnknownAuthority() {
    #expect(throws: PlanError.duplicateServer) { try MountPlan.parse(["/tmp/mcp", "--server", "a", "https://example.test", "--server", "a", "https://other.test"]) }
    #expect(throws: PlanError.invalidServerName) { try MountPlan.parse(["/tmp/mcp", "--server", "A", "https://example.test"]) }
    #expect(throws: PlanError.duplicateOption) { try MountPlan.parse(["https://example.test", "/tmp/mcp", "--tools", "--tools"]) }
    #expect(throws: PlanError.duplicateOption) { try MountPlan.parse(["https://example.test", "/tmp/mcp", "--tools", "--execute-tools", "--allow-tool", "run", "--allow-tool", "run"]) }
    #expect(throws: PlanError.invalidSyntax) { try MountPlan.parse(["https://example.test", "/tmp/mcp", "--allow-other"]) }
}

@Test func boundsAndStdioFailures() {
    #expect(throws: PlanError.limitExceeded) { try MountPlan.parse(Array(repeating: "x", count: 1025)) }
    #expect(throws: PlanError.limitExceeded) { try MountPlan.parse([String(repeating: "x", count: 16_385), "/tmp/mcp"]) }
    #expect(throws: PlanError.invalidCommand) { try MountPlan.parse(["stdio://", "/tmp/mcp"]) }
    #expect(throws: PlanError.invalidCommand) { try MountPlan.parse(["stdio://", "/tmp/mcp", "--", "program"]) }
    #expect(throws: PlanError.invalidCommand) { try MountPlan.parse(["https://example.test", "/tmp/mcp", "--", "/bin/demo"]) }
}
