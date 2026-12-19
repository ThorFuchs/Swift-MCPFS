// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
import JSON
import MCPClient
import MCPProtocol
import MCPFilesystemHost
@testable import MCPFilesystemRuntime

private enum ExchangeFailure: Error, Equatable { case lost }
private actor ExchangeWitness: ClientTransport {
    enum Mode: Sendable { case fail, waitForCancellation }
    let mode: Mode
    private(set) var requests: [OutgoingRequest] = []
    nonisolated var mirrorsToolParameters: Bool { true }
    init(_ mode: Mode) { self.mode = mode }
    func exchange(_ request: OutgoingRequest, receive: @escaping @Sendable (Data) async throws -> Void) async throws {
        requests.append(request)
        switch mode {
        case .fail: throw ExchangeFailure.lost
        case .waitForCancellation: try await Task.sleep(for: .seconds(3600))
        }
    }
}
private func outgoing() -> OutgoingRequest {
    .init(id: .integer(JSONNumber(integer: 1)), method: "tools/call", name: "run",
          body: Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"run","arguments":{"n":9007199254740993}}}"#.utf8),
          parameterHeaders: [("Mcp-Param-N", "9007199254740993")])
}

@Test func exchangeFailureLatchesAndNeverReplays() async throws {
    let terminal = SessionTerminal(), base = ExchangeWitness(.fail)
    let transport = RetiringHTTPTransport(base: base, terminal: terminal), request = outgoing()
    #expect(transport.mirrorsToolParameters)
    await #expect(throws: ExchangeFailure.lost) { try await transport.exchange(request) { _ in Issue.record("unexpected frame") } }
    try await terminal.wait()
    await #expect(throws: SessionTerminalError.retired) { try await transport.exchange(request) { _ in Issue.record("unexpected frame") } }
    let observed = await base.requests
    #expect(observed.count == 1)
    let sent = try #require(observed.first)
    #expect(sent.body == request.body && sent.method == request.method && sent.name == request.name)
    #expect(sent.parameterHeaders.first?.value == "9007199254740993")
}

@Test func ordinaryRequestCancellationDoesNotRetireTransport() async throws {
    let terminal = SessionTerminal(), base = ExchangeWitness(.waitForCancellation)
    let transport = RetiringHTTPTransport(base: base, terminal: terminal)
    let worker = Task { try await transport.exchange(outgoing()) { _ in Issue.record("unexpected frame") } }
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while await base.requests.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    let entered = await base.requests.count == 1
    worker.cancel()
    #expect(entered)
    do { try await worker.value; Issue.record("cancelled exchange completed normally") }
    catch is CancellationError {}
    try await terminal.requireOpen()
    await terminal.retire()
    try await terminal.wait()
}
