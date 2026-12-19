// SPDX-License-Identifier: Apache-2.0
import Foundation
import Logging
import Testing
import MCP
import MCPFilesystemHost
@testable import MCPFilesystemRuntime

private enum SendFailure: Error, Equatable { case lost }

/// A base transport that records what is sent and fails or blocks on demand.
private actor ScriptedTransport: Transport {
    enum Mode: Sendable { case fail, waitForCancellation, succeed }
    nonisolated let logger = Logger(label: "scripted")
    let mode: Mode
    private(set) var sent: [Data] = []
    private let inbound: AsyncThrowingStream<Data, Error>
    private let feed: AsyncThrowingStream<Data, Error>.Continuation
    init(_ mode: Mode) {
        self.mode = mode
        (inbound, feed) = AsyncThrowingStream<Data, Error>.makeStream()
    }
    func connect() async throws {}
    func disconnect() async { feed.finish() }
    func send(_ data: Data, options: TransportSendOptions) async throws {
        sent.append(data)
        switch mode {
        case .fail: throw SendFailure.lost
        case .waitForCancellation: try await Task.sleep(for: .seconds(3600))
        case .succeed: return
        }
    }
    func receive() async -> AsyncThrowingStream<Data, Error> { inbound }
    func deliver(_ frame: Data) { feed.yield(frame) }
    func fail() { feed.finish(throwing: SendFailure.lost) }
    func end() { feed.finish() }
}

private let frame = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"run","arguments":{"n":9007199254740993}}}"#.utf8)

@Test func sendFailureLatchesAndNeverReplays() async throws {
    let terminal = SessionTerminal(), base = ScriptedTransport(.fail)
    let transport = RetiringHTTPTransport(base: base, terminal: terminal)
    await #expect(throws: SendFailure.lost) { try await transport.send(frame, options: .init()) }
    try await terminal.wait()
    await #expect(throws: SessionTerminalError.retired) { try await transport.send(frame, options: .init()) }
    await #expect(throws: SessionTerminalError.retired) { try await transport.connect() }
    #expect(await base.sent == [frame])
}

@Test func ordinaryCancellationDoesNotRetireTransport() async throws {
    let terminal = SessionTerminal(), base = ScriptedTransport(.waitForCancellation)
    let transport = RetiringHTTPTransport(base: base, terminal: terminal)
    let worker = Task { try await transport.send(frame, options: .init()) }
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while await base.sent.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    worker.cancel()
    do { try await worker.value; Issue.record("cancelled send completed normally") } catch is CancellationError {}
    try await terminal.requireOpen()
    await terminal.retire()
    try await terminal.wait()
}

@Test func inboundFramesPassUntilTheStreamFails() async throws {
    let terminal = SessionTerminal(), base = ScriptedTransport(.succeed)
    let transport = RetiringHTTPTransport(base: base, terminal: terminal)
    try await transport.connect()
    try await transport.send(frame, options: .init())
    var frames = await transport.receive().makeAsyncIterator()
    await base.deliver(frame)
    #expect(try await frames.next() == frame)
    try await terminal.requireOpen()
    await base.fail()
    await #expect(throws: SendFailure.lost) { _ = try await frames.next() }
    try await terminal.wait()
}

@Test func inboundEndRetiresTheGeneration() async throws {
    let terminal = SessionTerminal(), base = ScriptedTransport(.succeed)
    let transport = RetiringHTTPTransport(base: base, terminal: terminal)
    var frames = await transport.receive().makeAsyncIterator()
    await base.end()
    #expect(try await frames.next() == nil)
    try await terminal.wait()
    await #expect(throws: SessionTerminalError.retired) { try await transport.send(frame, options: .init()) }
}
