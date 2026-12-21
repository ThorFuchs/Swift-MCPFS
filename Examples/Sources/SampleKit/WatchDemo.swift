import Foundation
import MCP
import MCPFilesystem
import MCPFilesystemSDK

private actor Revision {
    var value = 1
    func update() { value += 1 }
}

public struct WatchDemo: Sendable {
    public let before: String
    public let retained: String
    public let reopened: String

    public static func run() async throws -> Self {
        try Task.checkCancellation()
        let uri = "sample://weather/version"
        let revision = Revision()
        let server = Server(name: "weather", version: "1",
            capabilities: .init(resources: .init(subscribe: true, listChanged: true)),
            configuration: .init(protocolVersions: Version.stateless + Version.handshake))
        await server.addResource(Resource(name: "version", uri: uri, mimeType: "text/plain")) { _ in
            .init(contents: [.text("revision \(await revision.value)", uri: uri)], timeToLive: .seconds(30))
        }
        let (front, back) = InMemoryTransport.makePair()
        let client = Client(name: "snapshot-watch", version: "1")
        do {
            try await server.start(transport: back)
            try await client.connect(transport: front)
            let mount = try await SDKFilesystemBackend.discover(name: "weather", client: client,
                policy: .init(resources: true, resourceOptions: .init(watchURIs: [uri], maximumCacheTTL: .seconds(30))))
            guard let backend = mount.backend as? SDKFilesystemBackend else { throw SampleError.watch }
            let fs = try VirtualFilesystem(mounts: [mount], cache: FilesystemCachePolicy())
            let result: Self
            do { result = try await observe(uri, revision, server, backend, fs) }
            catch { await fs.shutdown(); throw error }
            await fs.shutdown()
            await client.disconnect()
            await server.stop()
            return result
        } catch {
            await client.disconnect()
            await server.stop()
            throw error
        }
    }

    private enum Event { case ready, updated }

    private static func observe(_ uri: String, _ revision: Revision, _ server: Server,
                                _ backend: SDKFilesystemBackend, _ fs: VirtualFilesystem) async throws -> Self {
        guard let file = try await fs.search("version").first else { throw SampleError.watch }
        let (events, sink) = AsyncThrowingStream<Event, Error>.makeStream()
        // The deadline only bounds a failed watch. Both reads synchronize on actual SDK events.
        return try await withThrowingTaskGroup(of: Void.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                sink.finish(throwing: SampleError.watch)
            }
            group.addTask {
                do {
                    try await backend.monitorResourceChanges(onAcknowledged: { sink.yield(.ready) }) { change in
                        guard case .updated(let key) = change, key == uri else { throw SampleError.watch }
                        try await fs.invalidate(mount: "weather", uri: key)
                        sink.yield(.updated)
                    }
                    sink.finish()
                } catch { sink.finish(throwing: error) }
            }
            var next = events.makeAsyncIterator()
            guard try await next.next() == .ready else {
                try Task.checkCancellation()
                throw SampleError.watch
            }
            let old = try await fs.open(file.path)
            let before = String(decoding: try await fs.read(old, offset: 0, count: 100), as: UTF8.self)
            await revision.update()
            try await server.notify(ResourceUpdatedNotification.message(.init(uri: uri)))
            guard try await next.next() == .updated else {
                try Task.checkCancellation()
                throw SampleError.watch
            }
            let retained = String(decoding: try await fs.read(old, offset: 0, count: 100), as: UTF8.self)
            let reopened = String(decoding: try await snapshot(fs, path: file.path), as: UTF8.self)
            try await fs.release(old)
            guard before == "revision 1", retained == before, reopened == "revision 2" else {
                throw SampleError.watch
            }
            try Task.checkCancellation()
            return Self(before: before, retained: retained, reopened: reopened)
        }
    }
}
