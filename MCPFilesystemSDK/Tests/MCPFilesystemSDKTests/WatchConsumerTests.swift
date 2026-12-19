// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
import MCP
import MCPFilesystem
import MCPFilesystemSDK

// Races between a resource watch and reads that are already in flight, on a
// real official Server and Client. Each read of the watched resource returns
// the next version; the first read can be held inside the server handler.

private let watchedURI = "resource://demo/watched"

private enum GateFailure: Error { case deadline, unexpectedEvent, unexpectedCompletion }

/// Rendezvous points between the test and the server's read handler.
private actor Gate {
    private(set) var reads = 0
    private var holdFirstRead: Bool
    private var entered = false
    private var released = false

    init(holdFirstRead: Bool) { self.holdFirstRead = holdFirstRead }

    /// Called by the server's read handler. Returns the version to serve.
    func read() async -> Int {
        reads += 1
        let version = reads
        if holdFirstRead && version == 1 {
            entered = true
            while !released { try? await Task.sleep(for: .milliseconds(5)) }
        }
        return version
    }

    func release() { released = true }

    func waitUntilFirstReadEntered() async throws {
        for _ in 0..<1000 where !entered { try await Task.sleep(for: .milliseconds(5)) }
        guard entered else { throw GateFailure.deadline }
    }
}

private actor Observed {
    private(set) var acknowledgements = 0
    private(set) var changes: [ResourceChange] = []
    func ack() { acknowledgements += 1 }
    func append(_ change: ResourceChange) { changes.append(change) }

    func waitForAck() async throws {
        for _ in 0..<1000 where acknowledgements == 0 { try await Task.sleep(for: .milliseconds(5)) }
        guard acknowledgements == 1 else { throw GateFailure.deadline }
    }

    func waitForChanges(_ count: Int) async throws {
        for _ in 0..<1000 where changes.count < count { try await Task.sleep(for: .milliseconds(5)) }
        guard changes.count == count else { throw GateFailure.deadline }
    }
}

private func withWatchedServer(holdFirstRead: Bool,
                               _ body: (Client, Server, Gate, SDKFilesystemBackend, VirtualFilesystem) async throws -> Void)
    async throws {
    let gate = Gate(holdFirstRead: holdFirstRead)
    let server = Server(name: "mcpfs-watch", version: "1",
        capabilities: .init(resources: .init(subscribe: true, listChanged: true)),
        configuration: .init(protocolVersions: Version.stateless + Version.handshake))
    await server.addResource(Resource(name: "watched", uri: watchedURI, mimeType: "text/plain")) { _ in
        let version = await gate.read()
        return .init(contents: [.text("version \(version)", uri: watchedURI)], timeToLive: .seconds(30))
    }
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)
    let client = Client(name: "mcpfs", version: "1")
    try await client.connect(transport: clientTransport)
    let fs: VirtualFilesystem
    let backend: SDKFilesystemBackend
    do {
        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(resources: true, resourceOptions: .init(watchURIs: [watchedURI],
                watchCatalogChanges: true, maximumCacheTTL: .seconds(30))))
        backend = try #require(mount.backend as? SDKFilesystemBackend)
        fs = try VirtualFilesystem(mounts: [mount], cache: FilesystemCachePolicy())
    } catch {
        await gate.release(); await client.disconnect(); await server.stop(); throw error
    }
    do {
        try await body(client, server, gate, backend, fs)
    } catch {
        await gate.release(); await fs.shutdown(); await client.disconnect(); await server.stop(); throw error
    }
    await gate.release(); await fs.shutdown(); await client.disconnect(); await server.stop()
}

/// Runs the watch until it ends, invalidating the VFS for each update.
private func monitor(_ backend: SDKFilesystemBackend, fs: VirtualFilesystem, observed: Observed) async throws {
    try await backend.monitorResourceChanges(onAcknowledged: { await observed.ack() }) { change in
        switch change {
        case .updated(let uri):
            guard uri.utf8.elementsEqual(watchedURI.utf8) else { throw GateFailure.unexpectedEvent }
            try await fs.invalidate(mount: "demo", uri: uri)
        case .invalidateAll: try await fs.invalidate(mount: "demo")
        case .catalogChanged: await fs.shutdown()
        }
        await observed.append(change)
    }
}

private func contents(_ fs: VirtualFilesystem, _ handle: MCPFilesystem.FileHandle) async throws -> String {
    String(decoding: try await fs.read(handle, offset: 0, count: 100), as: UTF8.self)
}

@Suite struct WatchConsumerTests {
    /// A read that entered before the acknowledgement may still finish, but
    /// its bytes must not seed the cache that the acknowledged watch guards.
    @Test func readEnteredBeforeAckCannotSeedCacheAfterAck() async throws {
        try await withWatchedServer(holdFirstRead: true) { _, _, gate, backend, fs in
            let observed = Observed()
            let file = try await path(fs, "resources", watchedURI)
            async let opening = fs.open(file)
            try await gate.waitUntilFirstReadEntered()
            let watch = Task { try await monitor(backend, fs: fs, observed: observed) }
            try await observed.waitForAck()
            // One watch per mount generation: a second claim never dispatches.
            await #expect(throws: ResourceFidelityError.watchEnded) {
                try await backend.monitorResourceChanges { _ in throw GateFailure.unexpectedEvent }
            }
            await gate.release()
            let old = try await opening
            #expect(try await contents(fs, old) == "version 1")
            let next = try await fs.open(file), warm = try await fs.open(file)
            #expect(try await contents(fs, next) == "version 2")
            #expect(try await contents(fs, warm) == "version 2")
            #expect(try await contents(fs, old) == "version 1")
            #expect(await gate.reads == 2)
            try await fs.release(old); try await fs.release(next); try await fs.release(warm)
            watch.cancel()
            _ = await watch.result
            #expect(await observed.acknowledgements == 1)
            #expect(await observed.changes.isEmpty)
        }
    }

    /// An update that arrives while a read is in flight detaches that read:
    /// its old bytes stay with its own handle and never reach the cache.
    @Test func notificationDetachesInFlightPublication() async throws {
        try await withWatchedServer(holdFirstRead: true) { _, server, gate, backend, fs in
            let observed = Observed()
            let watch = Task { try await monitor(backend, fs: fs, observed: observed) }
            try await observed.waitForAck()
            let file = try await path(fs, "resources", watchedURI)
            async let opening = fs.open(file)
            try await gate.waitUntilFirstReadEntered()
            try await server.notify(ResourceUpdatedNotification.message(.init(uri: watchedURI)))
            try await observed.waitForChanges(1)
            // Release the old provider response only after invalidate returned.
            await gate.release()
            let old = try await opening
            #expect(try await contents(fs, old) == "version 1")
            let next = try await fs.open(file), warm = try await fs.open(file)
            #expect(try await contents(fs, next) == "version 2")
            #expect(try await contents(fs, warm) == "version 2")
            #expect(try await contents(fs, old) == "version 1")
            #expect(await gate.reads == 2)
            try await fs.release(old); try await fs.release(next); try await fs.release(warm)
            watch.cancel()
            _ = await watch.result
            #expect(await observed.changes == [.updated(watchedURI)])
        }
    }

    /// Shutting the filesystem down during a read closes the read and the
    /// watch for good; nothing reopens the authority.
    @Test func shutdownDuringReadCannotReopenAuthority() async throws {
        try await withWatchedServer(holdFirstRead: true) { _, _, gate, backend, fs in
            let observed = Observed()
            let watch = Task { try await monitor(backend, fs: fs, observed: observed) }
            try await observed.waitForAck()
            let file = try await path(fs, "resources", watchedURI)
            async let opening = fs.open(file)
            try await gate.waitUntilFirstReadEntered()
            await fs.shutdown()
            watch.cancel()
            await #expect(throws: (any Error).self) { try await watch.value }
            await gate.release()
            do {
                _ = try await opening
                Issue.record("a read that raced shutdown must not complete")
            } catch FilesystemError.closed {}
            await #expect(throws: FilesystemError.closed) { try await fs.open(file) }
            await #expect(throws: ResourceFidelityError.watchEnded) {
                try await backend.monitorResourceChanges { _ in throw GateFailure.unexpectedEvent }
            }
            #expect(await observed.acknowledgements == 1)
            #expect(await observed.changes.isEmpty)
            #expect(await gate.reads == 1)
        }
    }

    /// After the watch ended, reads still work but grant no cache lifetime,
    /// and the watch cannot be claimed again.
    @Test(arguments: [false, true])
    func terminalAuthorityNeverReopens(catalogChange: Bool) async throws {
        try await withWatchedServer(holdFirstRead: false) { _, server, gate, backend, fs in
            let observed = Observed()
            let watch = Task { try await monitor(backend, fs: fs, observed: observed) }
            try await observed.waitForAck()
            if catalogChange {
                try await server.notify(ResourceListChangedNotification.message())
                await #expect(throws: ResourceFidelityError.watchEnded) { try await watch.value }
                #expect(await observed.changes == [.catalogChanged])
            } else {
                watch.cancel()
                await #expect(throws: (any Error).self) { try await watch.value }
                #expect(await observed.changes.isEmpty)
            }
            let snapshot = try await backend.readSnapshot(uri: watchedURI, kind: .resource)
            #expect(snapshot.bytes == Data("version 1".utf8))
            #expect(snapshot.cacheDeadline == nil && snapshot.cacheLifetime == nil)
            await #expect(throws: ResourceFidelityError.watchEnded) {
                try await backend.monitorResourceChanges { _ in throw GateFailure.unexpectedEvent }
            }
            #expect(await gate.reads == 1)
        }
    }

    /// A server that goes away ends the watch with an error, never silently.
    @Test func serverDisconnectEndsTheWatch() async throws {
        try await withWatchedServer(holdFirstRead: false) { client, server, _, backend, fs in
            let observed = Observed()
            let watch = Task { try await monitor(backend, fs: fs, observed: observed) }
            try await observed.waitForAck()
            await server.stop()
            await #expect(throws: (any Error).self) { try await watch.value }
            await #expect(throws: ResourceFidelityError.watchEnded) {
                try await backend.monitorResourceChanges { _ in throw GateFailure.unexpectedEvent }
            }
        }
    }
}
