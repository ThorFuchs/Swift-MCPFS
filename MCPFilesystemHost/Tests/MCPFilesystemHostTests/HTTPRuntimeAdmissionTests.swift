// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import MCPFilesystemHost

private func httpPlan(_ endpoint: String, _ options: [String] = []) throws -> MountPlan {
    try .parse([endpoint, "/tmp/mcp"] + options)
}

@Test func runtimeSnapshotsOnlyExplicitPerServerCredentials() throws {
    let p = try MountPlan.parse(["/tmp/mcp", "--server", "a", "https://example.test/a", "--resources", "--bearer-token-env", "A_TOKEN", "--server", "b", "https://example.test/b", "--tools", "--execute-tools", "--allow-tool", "run", "--bearer-token-env", "B_TOKEN", "--server", "c", "http://127.0.0.1:1234/mcp"])
    var reads: [String] = []
    let servers = try HTTPRuntimeAdmission.admit(p) { name in
        reads.append(name)
        return name == "A_TOKEN" ? "alpha+/==" : "beta.~_-"
    }
    #expect(reads == ["A_TOKEN", "B_TOKEN"])
    #expect(servers.map(\.name) == ["a", "b", "c"])
    #expect(servers[0].authorizationHeaders().first?.value == "Bearer alpha+/==")
    #expect(servers[1].authorizationHeaders().first?.value == "Bearer beta.~_-")
    #expect(servers[2].authorizationHeaders().isEmpty)
    #expect(servers[0].resources && !servers[0].tools)
    #expect(servers[1].allowedTools == [Data("run".utf8)] && servers[1].executableTools)
    #expect(String(reflecting: servers[0]) == "HTTPRuntimeServer(redacted)")
}

@Test func mixedStdioFailsBeforeReadingAnyCredential() throws {
    let p = try MountPlan.parse(["/tmp/mcp", "--server", "a", "https://example.test", "--bearer-token-env", "TOKEN", "--server", "b", "stdio://", "--command", "/bin/false"])
    var reads = 0
    #expect(throws: HTTPRuntimeAdmissionError.stdioNotAdmitted(1)) {
        try HTTPRuntimeAdmission.admit(p) { _ in reads += 1; return "secret" }
    }
    #expect(reads == 0)
}

@Test(arguments: ["http://example.test", "http://localhost", "http://127.1", "http://2130706433", "http://127.0.0.01", "http://127.0.0.1.example.test", "http://[::ffff:127.0.0.1]"])
func cleartextRuntimeRejectsAnythingExceptLiteralLoopback(endpoint: String) throws {
    let p = try httpPlan(endpoint)
    #expect(throws: HTTPRuntimeAdmissionError.cleartextNotAdmitted(0)) {
        try HTTPRuntimeAdmission.admit(p) { _ in Issue.record("unexpected credential lookup"); return nil }
    }
}

@Test(arguments: ["http://127.0.0.1", "http://127.0.0.1:1234/mcp", "http://[::1]:4321/mcp", "https://example.test/mcp"])
func approvedAnonymousRuntimeEndpoints(endpoint: String) throws {
    let servers = try HTTPRuntimeAdmission.admit(httpPlan(endpoint)) { _ in Issue.record("unexpected credential lookup"); return nil }
    #expect(servers.count == 1 && servers[0].authorizationHeaders().isEmpty)
}

@Test(arguments: ["http://%31%32%37.0.0.1", "https://example.test:"])
func rejectsAmbiguousAuthority(endpoint: String) throws {
    // The earlier syntax admission may already refuse a spelling. Either
    // layer refusing it is correct; no admitted runtime can interpret it.
    do {
        let plan = try httpPlan(endpoint)
        #expect(throws: HTTPRuntimeAdmissionError.invalidEndpoint(0)) {
            try HTTPRuntimeAdmission.admit(plan) { _ in Issue.record("unexpected lookup"); return nil }
        }
    } catch let error as PlanError {
        #expect(error == .invalidEndpoint)
    }
}

@Test(arguments: ["", "=", "a=b", "a b", "a\r\nX: b", "a\t", "é", "a:b", String(repeating: "a", count: 4097)])
func malformedBearerNeverAdmitted(token: String) throws {
    let plan = try httpPlan("https://example.test", ["--bearer-token-env", "TOKEN"])
    #expect(throws: HTTPRuntimeAdmissionError.invalidCredential(0)) {
        try HTTPRuntimeAdmission.admit(plan) { _ in token }
    }
}

@Test func missingBearerFailsClosed() throws {
    let plan = try httpPlan("https://example.test", ["--bearer-token-env", "TOKEN"])
    #expect(throws: HTTPRuntimeAdmissionError.missingCredential(0)) {
        try HTTPRuntimeAdmission.admit(plan) { _ in nil }
    }
}

@Test func sharedCredentialReferenceAndValueRejected() throws {
    func plan(_ second: String) throws -> MountPlan {
        try .parse(["/tmp/mcp", "--server", "a", "https://a.test", "--bearer-token-env", "TOKEN", "--server", "b", "https://b.test", "--bearer-token-env", second])
    }
    var reads = 0
    #expect(throws: HTTPRuntimeAdmissionError.sharedCredentialReference(1)) {
        try HTTPRuntimeAdmission.admit(plan("TOKEN")) { _ in reads += 1; return "secret" }
    }
    #expect(reads == 0)
    #expect(throws: HTTPRuntimeAdmissionError.sharedCredentialValue(1)) {
        try HTTPRuntimeAdmission.admit(plan("OTHER_TOKEN")) { _ in reads += 1; return "secret" }
    }
    #expect(reads == 2)
}

@Test func terminalEventLatchedBeforeMonitorAndNeverReopened() async throws {
    let terminal = SessionTerminal()
    try await terminal.requireOpen()
    await terminal.retire(); await terminal.retire()
    try await terminal.wait()
    await #expect(throws: SessionTerminalError.retired) { try await terminal.requireOpen() }
    await #expect(throws: SessionTerminalError.monitorAlreadyUsed) { try await terminal.wait() }
}

@Test func terminalMonitorIsCancellationCooperative() async throws {
    let terminal = SessionTerminal()
    let monitor = Task { try await terminal.wait() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while !(await terminal.hasMonitor) && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(1))
    }
    let entered = await terminal.hasMonitor
    monitor.cancel()
    #expect(entered)
    do { try await monitor.value; Issue.record("cancelled monitor completed normally") }
    catch is CancellationError {}
    try await terminal.requireOpen()
    await terminal.retire()
    await #expect(throws: SessionTerminalError.retired) { try await terminal.requireOpen() }
}

@Test func liveTerminalMonitorCompletesOnRetire() async throws {
    let terminal = SessionTerminal()
    let monitor = Task { try await terminal.wait() }
    await terminal.retire()
    try await monitor.value
    await #expect(throws: SessionTerminalError.retired) { try await terminal.requireOpen() }
}
