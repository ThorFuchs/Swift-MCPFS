import Foundation
import MCP
import MCPFilesystem
import MCPFilesystemSDK

enum SampleError: LocalizedError {
    case watch, endpoint, proxy, closed
    var errorDescription: String? {
        switch self {
        case .watch: "Expected the resource to change after its notification."
        case .endpoint: "Use HTTPS without credentials, a query or a fragment."
        case .proxy: "Check MCPFS_HTTPS_PROXY and MCPFS_CA_FILE."
        case .closed: "The catalog is closed."
        }
    }
}

/// Examples 01 and 05 share a small read-only catalog. Keep the SDK's own
/// descriptors so readers can see exactly what metadata discovery provides.
public actor LocalCatalog {
    private let filesystem: VirtualFilesystem
    private let sessions: [(Client, Server)]
    private var shutdown: Task<Void, Never>?

    private init(filesystem: VirtualFilesystem, sessions: [(Client, Server)]) {
        self.filesystem = filesystem
        self.sessions = sessions
    }

    public static func open() async throws -> LocalCatalog {
        try await open(servers: LocalServers.make())
    }

    static func open(servers: [Server]) async throws -> LocalCatalog {
        var sessions: [(Client, Server)] = []
        var mounts: [Mount] = []
        do {
            for server in servers {
                try Task.checkCancellation()
                let (front, back) = InMemoryTransport.makePair()
                let client = Client(name: "mcpfs-sample", version: "1")
                sessions.append((client, server))
                try await server.start(transport: back)
                try await client.connect(transport: front)
                let mount = try await SDKFilesystemBackend.discover(
                    name: server.info.name, client: client,
                    policy: .init(resources: true, tools: true, skills: true, allowedTools: [])
                )
                mounts.append(mount)
            }
            try Task.checkCancellation()
            let fs = try VirtualFilesystem(mounts: mounts, layout: .merged, hashing: .sdkSHA256)
            return LocalCatalog(filesystem: fs, sessions: sessions)
        } catch {
            // Complete cleanup even when the opening task has been cancelled.
            await Task { [sessions] in await stop(sessions) }.value
            throw error
        }
    }

    public func search(_ query: String) async throws -> [EntryDescriptor] {
        guard shutdown == nil else { throw SampleError.closed }
        return try await Self.metadata(filesystem, query)
    }

    private static func metadata(_ fs: isolated VirtualFilesystem, _ query: String) throws -> [EntryDescriptor] {
        try fs.search(query).map { try fs.describe($0.path) }
    }

    public func read(_ path: String) async throws -> Data {
        guard shutdown == nil else { throw SampleError.closed }
        return try await snapshot(filesystem, path: path)
    }

    public func close() async {
        if let shutdown { return await shutdown.value }
        let task = Task { [filesystem, sessions] in
            await filesystem.shutdown()
            await Self.stop(sessions)
        }
        shutdown = task
        await task.value
    }

    private static func stop(_ sessions: [(Client, Server)]) async {
        for (client, server) in sessions {
            await client.disconnect()
            await server.stop()
        }
    }
}
