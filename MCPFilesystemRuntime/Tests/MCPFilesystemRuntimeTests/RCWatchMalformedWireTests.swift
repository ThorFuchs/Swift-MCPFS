// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import Synchronization
import Testing
import JSON
import MCPProtocol
import MCPClient
import MCPHTTPClient
import MCPFilesystem
import MCPFilesystemSDK
import AsyncHTTPClient

// W05 malformed-wire negative. A raw owned loopback HTTP/1.1 peer writes real
// bytes to the real `HTTPClientTransport` + `Client` validator + consumer
// backend. It is not the SDK server, not TLS, not FUSE and not a silent-peer
// witness. Every listen ends in a non-graceful error: never `watchEnded`, never
// a positive cache lifetime, never a second listen on the same authority.
private let mwURI = "resource://demo/text"
private let mwOtherURI = "resource://demo/other"
private let mwFilter = #"{"resourceSubscriptions":["resource://demo/text","resource://demo/other"],"resourcesListChanged":true}"#

enum MalformedWireMode: String, Sendable, CaseIterable {
    /// One complete SSE event whose data is not JSON.
    case invalidJSONEvent
    /// Stream EOF in the middle of an event's data line.
    case truncatedEvent
    /// A JSON event that is not an object.
    case nonObjectEvent
    /// Clean EOF after the ACK without a terminal result.
    case eofWithoutTerminal
    /// A listen response with an unadmitted media type.
    case wrongContentType
}

private enum MalformedWireFailure: Error, Sendable { case listener, unexpectedEvent, unexpectedCompletion }

/// Owned loopback peer. Counts requests by `Mcp-Method`; answers one request
/// per connection with `Connection: close`.
private final class MalformedWirePeer: Sendable {
    let mode: MalformedWireMode
    let port: UInt16
    private let listener: Int32
    private let state = Mutex<(discover: Int, list: Int, read: Int, listen: Int, other: Int)>((0, 0, 0, 0, 0))
    private let stopped = Mutex(false)

    init(_ mode: MalformedWireMode) throws {
        self.mode = mode
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        guard fd >= 0 else { throw MalformedWireFailure.listener }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 8) == 0 else { close(fd); throw MalformedWireFailure.listener }
        var actual = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard named == 0 else { close(fd); throw MalformedWireFailure.listener }
        listener = fd
        port = UInt16(bigEndian: actual.sin_port)
        let peer = self
        Thread.detachNewThread { peer.acceptLoop() }
    }

    func counts() -> [Int] {
        state.withLock { [$0.discover, $0.list, $0.read, $0.listen, $0.other] }
    }

    func stop() {
        let first = stopped.withLock { value -> Bool in defer { value = true }; return !value }
        guard first else { return }
        // shutdown wakes a blocked accept on Linux; the loop then closes it.
        _ = shutdown(listener, Int32(SHUT_RDWR))
    }

    private func acceptLoop() {
        while true {
            let connection = accept(listener, nil, nil)
            if connection < 0 {
                if errno == EINTR && !stopped.withLock({ $0 }) { continue }
                break
            }
            serve(connection)
            close(connection)
        }
        close(listener)
    }

    private func readRequest(_ fd: Int32) -> (headers: [String: String], body: [UInt8])? {
        var buffer: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 4096)
        let terminator: [UInt8] = [13, 10, 13, 10]
        var headerEnd: Int?
        while headerEnd == nil {
            let n = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            guard n > 0, buffer.count + n <= 64 * 1024 else { return nil }
            buffer.append(contentsOf: chunk[0..<n])
            if buffer.count >= 4 {
                for index in 0...(buffer.count - 4) where Array(buffer[index..<index + 4]) == terminator {
                    headerEnd = index; break
                }
            }
        }
        guard let end = headerEnd else { return nil }
        let head = String(decoding: buffer[0..<end], as: UTF8.self)
        var headers: [String: String] = [:]
        for line in head.split(separator: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        guard (0...(1024 * 1024)).contains(length) else { return nil }
        var body = Array(buffer[(end + 4)...])
        while body.count < length {
            let n = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            guard n > 0 else { return nil }
            body.append(contentsOf: chunk[0..<n])
        }
        return (headers, Array(body.prefix(length)))
    }

    private func send(_ fd: Int32, _ bytes: [UInt8]) {
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBytes { Glibc.send(fd, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
            guard n > 0 else { return }
            offset += n
        }
    }

    private func json(_ fd: Int32, _ text: String) {
        let body = Array(text.utf8)
        send(fd, Array("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body)
    }

    private func serve(_ fd: Int32) {
        guard let (headers, body) = readRequest(fd),
              let raw = try? WireCodec.parse(body, limits: .balanced).result,
              let idValue = raw.objectValue?["id"],
              let idBytes = try? WireCodec.write(idValue, limits: .balanced).result else { return }
        let id = String(decoding: idBytes, as: UTF8.self)
        func result(_ payload: String) -> String { #"{"jsonrpc":"2.0","id":\#(id),"result":\#(payload)}"# }
        switch headers["mcp-method"] {
        case "server/discover":
            state.withLock { $0.discover += 1 }
            json(fd, result(#"{"resultType":"complete","ttlMs":0,"cacheScope":"private","supportedVersions":["2026-07-28"],"capabilities":{"resources":{"subscribe":true,"listChanged":true}}}"#))
        case "resources/list":
            state.withLock { $0.list += 1 }
            json(fd, result(#"{"resultType":"complete","ttlMs":0,"cacheScope":"private","resources":[{"uri":"resource://demo/text","name":"text"},{"uri":"resource://demo/other","name":"other"}]}"#))
        case "resources/read":
            let version = state.withLock { value -> Int in value.read += 1; return value.read }
            json(fd, result(#"{"resultType":"complete","ttlMs":30000,"cacheScope":"private","contents":[{"uri":"resource://demo/text","text":"version \#(version)"}]}"#))
        case "subscriptions/listen":
            state.withLock { $0.listen += 1 }
            let type = mode == .wrongContentType ? "text/plain" : "text/event-stream"
            send(fd, Array("HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8))
            let ack = #"{"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":\#(id)},"notifications":\#(mwFilter)}}"#
            send(fd, Array("data: \(ack)\n\n".utf8))
            switch mode {
            case .invalidJSONEvent:
                send(fd, Array("data: {\"jsonrpc\":\"2.0\",\"method\":\n\n".utf8))
            case .truncatedEvent:
                send(fd, Array("data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/upd".utf8))
            case .nonObjectEvent:
                send(fd, Array("data: [1,2,3]\n\n".utf8))
            case .eofWithoutTerminal, .wrongContentType:
                break
            }
            // Abrupt EOF, no terminal result. The ACK is never followed by a
            // well-formed completion on any mode.
        default:
            state.withLock { $0.other += 1 }
        }
    }
}

private actor MalformedWireObserved {
    private var acknowledgements = 0
    private var changes: [ResourceChange] = []
    func ack() { acknowledgements += 1 }
    func append(_ change: ResourceChange) { changes.append(change) }
    func receipt() -> (Int, [ResourceChange]) { (acknowledgements, changes) }
}

@Suite(.serialized) struct RCWatchMalformedWireTests {
    @Test(arguments: MalformedWireMode.allCases)
    func malformedWireIsNeverGracefulAndNeverReopens(mode: MalformedWireMode) async throws {
        let peer = try MalformedWirePeer(mode)
        defer { peer.stop() }
        let owner = HTTPClient(configuration: .init(redirectConfiguration: .disallow, proxy: nil))
        do {
            let endpoint = try #require(URL(string: "http://127.0.0.1:\(peer.port)/mcp"))
            let client = Client(transport: HTTPClientTransport(endpoint: endpoint, client: owner, timeout: .seconds(10)))
            let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
                policy: .init(resources: true, resourceOptions: .init(watchURIs: [mwURI, mwOtherURI],
                    watchCatalogChanges: true, maximumCacheTTL: .seconds(30))))
            let backend = try #require(mount.backend as? SDKFilesystemBackend)
            #expect(peer.counts() == [1, 1, 0, 0, 0])
            let observed = MalformedWireObserved()
            var failure: (any Error)?
            do {
                try await backend.monitorResourceChanges(onAcknowledged: { await observed.ack() }) { change in
                    await observed.append(change)
                    throw MalformedWireFailure.unexpectedEvent
                }
                throw MalformedWireFailure.unexpectedCompletion
            } catch ResourceFidelityError.watchEnded {
                Issue.record("malformed wire was attributed as graceful completion")
            } catch MalformedWireFailure.unexpectedCompletion {
                Issue.record("listen returned normally")
            } catch {
                failure = error
            }
            let caught = try #require(failure)
            switch mode {
            case .eofWithoutTerminal:
                #expect(caught as? ClientError == .noResponse)
            case .nonObjectEvent:
                #expect(caught as? ClientError == .invalidResponse("message is not an object"))
            case .wrongContentType:
                #expect(caught as? HTTPClientTransportError == .contentType("text/plain"))
            case .invalidJSONEvent, .truncatedEvent:
                // Upstream JSON syntax errors propagate unchanged (ClientError
                // documents this); they are not validator or lifecycle errors.
                let syntax = try #require(caught as? JSONFailure, "\(String(reflecting: caught))")
                #expect(syntax.category == .syntax)
            }
            let (ackCount, changes) = await observed.receipt()
            #expect(ackCount == (mode == .wrongContentType ? 0 : 1))
            #expect(changes.isEmpty)
            // Terminal watch authority grants no positive cache lifetime.
            let first = try await backend.readSnapshot(uri: mwURI, kind: .resource)
            #expect(first.bytes == Data("version 1".utf8))
            #expect(first.cacheDeadline == nil && first.cacheLifetime == nil)
            await #expect(throws: ResourceFidelityError.watchEnded) {
                try await backend.monitorResourceChanges { _ in throw MalformedWireFailure.unexpectedEvent }
            }
            // Exactly one listen and no replay of any request.
            #expect(peer.counts() == [1, 1, 1, 1, 0])
        } catch {
            try await owner.shutdown()
            throw error
        }
        try await owner.shutdown()
    }
}
