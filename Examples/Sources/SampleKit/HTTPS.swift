import Foundation
import MCP
import MCPFilesystem
import MCPFilesystemSDK
#if os(Linux)
import AsyncHTTPClient
import MCPAsyncHTTPClientTransport
import NIOSSL
#endif

public enum HTTPS {
    public static func endpoint(_ address: String) throws -> URL {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines),
                            encodingInvalidCharacters: false), validAuthority(url),
              url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              (1...65535).contains(url.port ?? 443) else { throw SampleError.endpoint }
        return url
    }

    static func validAuthority(_ url: URL) -> Bool {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = parts.percentEncodedHost, !host.isEmpty, !host.contains("%") else { return false }
        // Foundation reports nil for both a missing port and an overflowing
        // port. Rebuilding the authority also catches a dangling colon.
        if parts.port == nil {
            parts.port = nil
            return parts.url == url
        }
        return true
    }

    #if os(Linux)
    static func httpClient() throws -> HTTPClient {
        var config = HTTPClient.Configuration(redirectConfiguration: .disallow,
            timeout: .init(connect: .seconds(10), read: .seconds(20)))
        let environment = ProcessInfo.processInfo.environment
        if let address = environment["MCPFS_HTTPS_PROXY"] {
            guard let url = URL(string: address, encodingInvalidCharacters: false),
                  url.scheme == "http", validAuthority(url), let host = url.host,
                  let port = url.port, (1...65535).contains(port),
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                  url.path.isEmpty || url.path == "/" else { throw SampleError.proxy }
            config.proxy = .server(host: host, port: port)
        }
        if let bundle = environment["MCPFS_CA_FILE"] {
            guard bundle.hasPrefix("/"), FileManager.default.isReadableFile(atPath: bundle)
            else { throw SampleError.proxy }
            var tls = TLSConfiguration.makeClientConfiguration()
            tls.trustRoots = .file(bundle)
            config.tlsConfiguration = tls
        }
        return HTTPClient(eventLoopGroup: HTTPClient.defaultEventLoopGroup, configuration: config)
    }
    #endif
}

extension HTTPS {
    /// Connect only when explicitly requested by example 02.
    public static func search(_ address: String, query: String) async throws -> [String] {
        let url = try endpoint(address)
        #if os(Linux)
        let http = try httpClient()
        let paths: [String]
        do {
            let transport = AsyncHTTPClientTransport(endpoint: url,
                configuration: .init(opensStandaloneStream: false), httpClient: http)
            paths = try await search(transport, query: query)
        } catch {
            try? await Task { try await http.shutdown() }.value
            throw error
        }
        try await Task { try await http.shutdown() }.value
        return paths
        #else
        let config = HTTPClientTransport.defaultConfiguration
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let transport = HTTPClientTransport(endpoint: url, configuration: config, opensStandaloneStream: false)
        return try await search(transport, query: query)
        #endif
    }

    static func search(_ transport: any Transport, query: String,
                       timeout: Duration = .seconds(45)) async throws -> [String] {
        let client = Client(name: "mcpfs-public-servers", version: "1",
            configuration: .init(connectTimeout: .seconds(18), requestTimeout: .init(.seconds(20))))
        do {
            try await client.connect(transport: transport)
            let mount = try await withThrowingTaskGroup(of: Mount.self) { tasks in
                tasks.addTask {
                    try await SDKFilesystemBackend.discover(name: "docs", client: client,
                        policy: .init(resources: true, tools: true, skills: true, allowedTools: []))
                }
                tasks.addTask {
                    try await Task.sleep(for: timeout)
                    throw URLError(.timedOut)
                }
                defer { tasks.cancelAll() }
                guard let mount = try await tasks.next() else { throw CancellationError() }
                return mount
            }
            let fs = try VirtualFilesystem(mounts: [mount], layout: .merged, hashing: .sdkSHA256)
            let paths: [String]
            do { paths = try await fs.search(query).map(\.path) }
            catch { await fs.shutdown(); throw error }
            await fs.shutdown()
            await client.disconnect()
            return paths
        } catch {
            await Task { await client.disconnect() }.value
            throw error
        }
    }
}
