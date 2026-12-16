// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
import JSON
import MCPProtocol
import MCPClient
import MCPFilesystem
import MCPFilesystemSDK

// Scripted transport only. Uses the public SDK validator/correlation and the
// real consumer backend. Not an HTTP, FUSE, or silent-peer lifetime witness.
private let rcURI = "resource://demo/text"
private let rcOtherURI = "resource://demo/other"
private let rcPath = "/demo/resources/resource/demo/text"
private let rcFilter = #"{"resourceSubscriptions":["resource://demo/text","resource://demo/other"],"resourcesListChanged":true}"#
private let rcPartial = #"{"resourceSubscriptions":["resource://demo/text"],"resourcesListChanged":true}"#

private enum RCWatchFailure: Error, Equatable, Sendable {
    case unexpectedRequest, unexpectedEvent, unexpectedCompletion, disconnected, rendezvousDeadline
}
enum RCWatchMode: String, Sendable, CaseIterable {
    case exactClose, partialAck, duplicateAck, foreignAck, preAckUpdate, preAckCompletion
    case foreignUpdate, disconnect, catalog, delayedAckRead, pendingInvalidation
}
private enum RCMarker: Hashable, Sendable {
    case listenEntered, firstReadEntered, permitAck, ackDelivered, permitUpdate, updateDelivered, releaseRead, close
}
private actor RCWatchScript: ClientTransport {
    let mode: RCWatchMode
    private var marks = Set<RCMarker>()
    private var reads = 0, listens = 0, discovers = 0, listings = 0
    init(_ mode: RCWatchMode) { self.mode = mode }
    func mark(_ marker: RCMarker) { marks.insert(marker) }
    func counts() -> [Int] { [discovers, listings, reads, listens] }
    func wait(_ marker: RCMarker) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !marks.contains(marker) {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw RCWatchFailure.rendezvousDeadline }
            try await Task.sleep(for: .milliseconds(2))
        }
        try Task.checkCancellation()
    }
    private func result(_ id: String, _ payload: String) -> Data {
        Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(payload)}"#.utf8)
    }
    private func ack(_ id: String, _ filter: String) -> Data {
        Data(#"{"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":\#(id)},"notifications":\#(filter)}}"#.utf8)
    }
    private func update(_ id: String, _ uri: String) -> Data {
        // Both admitted and deliberately foreign URI constants are ASCII.
        Data(#"{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":\#(id)},"uri":"\#(uri)"}}"#.utf8)
    }
    private func complete(_ id: String) -> Data {
        result(id, #"{"resultType":"complete","_meta":{"io.modelcontextprotocol/subscriptionId":\#(id)}}"#)
    }
    func exchange(_ request: OutgoingRequest, receive: @escaping @Sendable (Data) async throws -> Void) async throws {
        let id = String(decoding: try WireCodec.write(request.id.value, limits: .balanced).result, as: UTF8.self)
        switch request.method {
        case "server/discover":
            discovers += 1
            guard discovers == 1 else { throw RCWatchFailure.unexpectedRequest }
            try await receive(result(id, #"{"resultType":"complete","ttlMs":0,"cacheScope":"private","supportedVersions":["2026-07-28"],"capabilities":{"resources":{"subscribe":true,"listChanged":true}}}"#))
        case "resources/list":
            listings += 1
            guard listings == 1 else { throw RCWatchFailure.unexpectedRequest }
            try await receive(result(id, #"{"resultType":"complete","ttlMs":0,"cacheScope":"private","resources":[{"uri":"resource://demo/text","name":"text"},{"uri":"resource://demo/other","name":"other"}]}"#))
        case "resources/read":
            guard request.name == rcURI else { throw RCWatchFailure.unexpectedRequest }
            reads += 1
            let version = reads
            if version == 1 && (mode == .delayedAckRead || mode == .pendingInvalidation) {
                mark(.firstReadEntered)
                try await wait(.releaseRead)
            }
            try await receive(result(id, #"{"resultType":"complete","ttlMs":30000,"cacheScope":"private","contents":[{"uri":"resource://demo/text","text":"version \#(version)"}]}"#))
        case "subscriptions/listen":
            listens += 1
            guard listens == 1 else { throw RCWatchFailure.unexpectedRequest }
            let raw = try WireCodec.parse(Array(request.body), limits: .balanced).result
            let filter = raw.objectValue?["params"]?.objectValue?["notifications"]?.objectValue
            let uris = filter?["resourceSubscriptions"]?.arrayValue?.compactMap(\.stringValue) ?? []
            guard uris.count == 2, Set(uris.map { Data($0.utf8) }) == Set([Data(rcURI.utf8), Data(rcOtherURI.utf8)]),
                  filter?["resourcesListChanged"]?.booleanValue == true else { throw RCWatchFailure.unexpectedRequest }
            mark(.listenEntered)
            switch mode {
            case .partialAck:
                try await receive(ack(id, rcPartial))
            case .foreignAck:
                try await receive(ack(#""foreign-subscription""#, rcFilter))
            case .preAckUpdate:
                try await receive(update(id, rcURI))
            case .preAckCompletion:
                try await receive(complete(id))
            default:
                if mode == .delayedAckRead { try await wait(.permitAck) }
                try await receive(ack(id, rcFilter)); mark(.ackDelivered)
                switch mode {
                case .duplicateAck: try await receive(ack(id, rcFilter))
                case .foreignUpdate: try await receive(update(id, "resource://demo/unadmitted"))
                case .disconnect: throw RCWatchFailure.disconnected
                case .catalog:
                    try await receive(Data(#"{"jsonrpc":"2.0","method":"notifications/resources/list_changed","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":\#(id)}}}"#.utf8))
                case .pendingInvalidation:
                    try await wait(.permitUpdate)
                    try await receive(update(id, rcURI)); mark(.updateDelivered)
                    try await wait(.close); try await receive(complete(id))
                case .delayedAckRead:
                    try await wait(.close); try await receive(complete(id))
                case .exactClose: try await receive(complete(id))
                default: throw RCWatchFailure.unexpectedRequest
                }
            }
        default: throw RCWatchFailure.unexpectedRequest
        }
    }
}

private actor RCWatchObserved {
    private var acknowledgements = 0
    private var changes: [ResourceChange] = []
    func ack() { acknowledgements += 1 }
    func append(_ change: ResourceChange) { changes.append(change) }
    func receipt() -> (Int, [ResourceChange]) { (acknowledgements, changes) }
}
private func rcDiscover(_ script: RCWatchScript) async throws -> Mount {
    try await SDKFilesystemBackend.discover(name: "demo", client: Client(transport: script),
        policy: .init(resources: true, resourceOptions: .init(watchURIs: [rcURI, rcOtherURI],
            watchCatalogChanges: true, maximumCacheTTL: .seconds(30))))
}
private func rcMonitor(_ backend: SDKFilesystemBackend, fs: VirtualFilesystem, observed: RCWatchObserved) async throws {
    do {
        try await backend.monitorResourceChanges(onAcknowledged: { await observed.ack() }) { change in
            guard case .updated(let uri) = change, uri.utf8.elementsEqual(rcURI.utf8) else { throw RCWatchFailure.unexpectedEvent }
            try await fs.invalidate(mount: "demo", uri: uri)
            await observed.append(change)
        }
        throw RCWatchFailure.unexpectedCompletion
    } catch ResourceFidelityError.watchEnded {
        // Only the explicit terminal path is expected in these controlled tests.
    }
}

@Suite struct RCWatchConsumerTests {
    @Test(arguments: [RCWatchMode.exactClose, .partialAck, .duplicateAck, .foreignAck, .preAckUpdate,
                     .preAckCompletion, .foreignUpdate, .disconnect, .catalog])
    func terminalAuthorityNeverReopens(mode: RCWatchMode) async throws {
        let script = RCWatchScript(mode), observed = RCWatchObserved()
        let mount = try await rcDiscover(script)
        let backend = try #require(mount.backend as? SDKFilesystemBackend)
        #expect(await script.counts() == [1,1,0,0])
        do {
            try await backend.monitorResourceChanges(onAcknowledged: { await observed.ack() }) { change in
                await observed.append(change)
            }
            throw RCWatchFailure.unexpectedCompletion
        } catch ResourceFidelityError.watchMismatch {
            try #require(mode == .partialAck)
        } catch ResourceFidelityError.watchEnded {
            try #require(mode == .exactClose || mode == .catalog)
        } catch ClientError.invalidResponse(_) {
            try #require([RCWatchMode.duplicateAck, .foreignAck, .preAckUpdate, .preAckCompletion, .foreignUpdate].contains(mode))
        } catch RCWatchFailure.disconnected {
            try #require(mode == .disconnect)
        } catch { throw error }
        let (ackCount, changes) = await observed.receipt()
        let expectedAck = [RCWatchMode.exactClose, .duplicateAck, .foreignUpdate, .disconnect, .catalog].contains(mode) ? 1 : 0
        #expect(ackCount == expectedAck)
        #expect(changes == (mode == .catalog ? [.catalogChanged] : []))
        // Direct backend reads do not own a VFS: verify that terminal watch
        // authority cannot grant positive caching even if a provider is usable.
        let snapshot = try await backend.readSnapshot(uri: rcURI, kind: .resource)
        #expect(snapshot.bytes == Data("version 1".utf8))
        #expect(snapshot.cacheDeadline == nil && snapshot.cacheLifetime == nil)
        await #expect(throws: ResourceFidelityError.watchEnded) {
            try await backend.monitorResourceChanges { _ in throw RCWatchFailure.unexpectedEvent }
        }
        #expect(await script.counts() == [1,1,1,1])
    }

    @Test func readEnteredBeforeAckCannotSeedCacheAfterAck() async throws {
        let script = RCWatchScript(.delayedAckRead), observed = RCWatchObserved()
        let mount = try await rcDiscover(script), backend = try #require(mount.backend as? SDKFilesystemBackend)
        let fs = try VirtualFilesystem(mounts: [mount], layout: .hierarchical, cache: FilesystemCachePolicy())
        do {
            async let opening = fs.open(rcPath)
            try await script.wait(.firstReadEntered)
            async let monitoring: Void = rcMonitor(backend, fs: fs, observed: observed)
            try await script.wait(.listenEntered)
            // Single claim on the public backend; second listen must not dispatch.
            await #expect(throws: ResourceFidelityError.watchEnded) {
                try await backend.monitorResourceChanges { _ in throw RCWatchFailure.unexpectedEvent }
            }
            await script.mark(.permitAck); try await script.wait(.ackDelivered)
            await script.mark(.releaseRead)
            let old = try await opening
            #expect(try await fs.read(old, offset: 0, count: 100) == Data("version 1".utf8))
            let next = try await fs.open(rcPath), warm = try await fs.open(rcPath)
            #expect(try await fs.read(next, offset: 0, count: 100) == Data("version 2".utf8))
            #expect(try await fs.read(warm, offset: 0, count: 100) == Data("version 2".utf8))
            #expect(try await fs.read(old, offset: 0, count: 100) == Data("version 1".utf8))
            #expect(await script.counts() == [1,1,2,1])
            try await fs.release(old); try await fs.release(next); try await fs.release(warm)
            await script.mark(.close); try await monitoring
            let (ackCount, changes) = await observed.receipt()
            #expect(ackCount == 1 && changes.isEmpty)
        } catch { await fs.shutdown(); throw error }
        await fs.shutdown()
    }

    @Test func notificationDetachesInFlightPublication() async throws {
        let script = RCWatchScript(.pendingInvalidation), observed = RCWatchObserved()
        let mount = try await rcDiscover(script), backend = try #require(mount.backend as? SDKFilesystemBackend)
        let fs = try VirtualFilesystem(mounts: [mount], layout: .hierarchical, cache: FilesystemCachePolicy())
        do {
            async let monitoring: Void = rcMonitor(backend, fs: fs, observed: observed)
            try await script.wait(.ackDelivered)
            async let opening = fs.open(rcPath)
            try await script.wait(.firstReadEntered)
            await script.mark(.permitUpdate); try await script.wait(.updateDelivered)
            // Only release the old provider response after invalidate returned.
            await script.mark(.releaseRead)
            let old = try await opening
            #expect(try await fs.read(old, offset: 0, count: 100) == Data("version 1".utf8))
            let next = try await fs.open(rcPath), warm = try await fs.open(rcPath)
            #expect(try await fs.read(next, offset: 0, count: 100) == Data("version 2".utf8))
            #expect(try await fs.read(warm, offset: 0, count: 100) == Data("version 2".utf8))
            #expect(try await fs.read(old, offset: 0, count: 100) == Data("version 1".utf8))
            #expect(await script.counts() == [1,1,2,1])
            try await fs.release(old); try await fs.release(next); try await fs.release(warm)
            await script.mark(.close); try await monitoring
            let (ackCount, changes) = await observed.receipt()
            #expect(ackCount == 1 && changes == [.updated(rcURI)])
        } catch { await fs.shutdown(); throw error }
        await fs.shutdown()
    }
}
