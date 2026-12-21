import Foundation
import MCP
import Testing
@testable import SampleKit

@Test func admissionBeforeConnecting() throws {
    for invalid in ["http://example.org", "https:///mcp", "https://user@example.org", "file:///tmp/foo",
                    "https://example.org/?q=a", "https://example.org/#fragment", "https://example.org:0",
                    "https://example.org:/mcp", "https://example.org:99999999999999999999999/mcp",
                    "https://example.org:65536/mcp", "https://example.org%2fother/mcp"] {
        #expect(throws: SampleError.endpoint) { try HTTPS.endpoint(invalid) }
    }
    #expect(try HTTPS.endpoint("https://example.org/mcp").host == "example.org")
}

@Test func searchClosesClientAfterSuccess() async throws {
    let server = try await LocalServers.make()[0]
    let (front, back) = InMemoryTransport.makePair()
    try await server.start(transport: back)
    do {
        let hits = try await HTTPS.search(front, query: "echo")
        #expect(hits == ["/tools/echo"])
        await #expect(throws: MCPError.connectionClosed) { try await front.connect() }
    } catch { await server.stop(); throw error }
    await server.stop()
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func interruptedDiscoveryClosesClient(cancel: Bool) async throws {
    let server = Server(name: "slow", version: "1", capabilities: .init(tools: .init()))
    let (started, signal) = AsyncStream<Void>.makeStream()
    let (gate, release) = AsyncStream<Void>.makeStream()
    await server.setHandler(for: ListTools.self) { _, _ in
        signal.yield(())
        for await _ in gate {}
        return .init(tools: [])
    }
    let (front, back) = InMemoryTransport.makePair()
    try await server.start(transport: back)
    let task = Task {
        defer { signal.finish() }
        return try await HTTPS.search(front, query: "", timeout: cancel ? .seconds(30) : .milliseconds(200))
    }
    if cancel {
        for await _ in started { break }
        task.cancel()
    }
    await #expect(throws: (any Error).self) { try await task.value }
    release.finish()
    await #expect(throws: MCPError.connectionClosed) { try await front.connect() }
    await server.stop()
}
