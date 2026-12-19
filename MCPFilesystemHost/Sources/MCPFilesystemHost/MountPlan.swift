// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Configuration admission only. No path, network, credential or process access.
public enum PlanError: String, Error, Equatable, Sendable {
    case invalidSyntax, limitExceeded, invalidMountpoint, invalidServerName
    case duplicateServer, invalidEndpoint, invalidCommand, invalidCredentialReference
    case invalidToolPolicy, duplicateOption, invalidResourcePolicy
}

/// A validated mount configuration: one mountpoint and its servers.
public struct MountPlan: Sendable {
    /// Resource options of one server, beyond the defaults.
    public struct ResourceFeatures: Sendable {
        /// How a resource read becomes file bytes.
        public enum Representation: String, Sendable {
            /// Exactly one content part, as its raw bytes.
            case exactSingle
            /// All content parts, as an ordered JSON document.
            case orderedContents
            /// The whole validated read result, as JSON.
            case validatedEnvelope
        }
        /// One concrete resource granted from a resource template.
        public struct Binding: Sendable {
            /// The URI template.
            public let template: String
            /// The URI that the template expands to.
            public let uri: String
            /// The template variable that is bound.
            public let variable: String
            /// The variable's value.
            public let value: String
        }
        /// How resource reads become file bytes.
        public var representation: Representation = .exactSingle
        /// Concrete resources granted from templates.
        public var bindings: [Binding] = []
        /// Resource URIs to watch for updates.
        public var watchURIs: [String] = []
        /// Whether to watch for resource catalog changes.
        public var watchCatalog = false
        /// The longest a watched resource may be cached, in milliseconds.
        public var cacheMilliseconds: Int64? = nil
        /// Whether skills that change between reads are projected.
        public var dynamicSkills = false
        /// Whether every option has its default value.
        public var isDefault: Bool { representation == .exactSingle && bindings.isEmpty && watchURIs.isEmpty && !watchCatalog && cacheMilliseconds == nil && !dynamicSkills }
    }
    /// One MCP server of the plan.
    public struct Server: Sendable {
        /// How to reach the server.
        public enum Endpoint: Sendable {
            /// A Streamable HTTP endpoint, with the name of the environment
            /// variable that holds its bearer token, if any.
            case http(url: String, bearerTokenEnvironment: String?)
            /// A server process started with this argument vector.
            case stdio(argv: [String])
        }
        /// The server's mount name, unique in the plan.
        public let name: String
        /// How to reach the server.
        public let endpoint: Endpoint
        /// Whether resources are projected.
        public let resources: Bool
        /// Whether skills are projected.
        public let skills: Bool
        /// Whether tools are projected.
        public let tools: Bool
        /// Whether projected tools may be executed.
        public let executableTools: Bool
        /// The UTF-8 names of the tools that may be executed.
        public let allowedTools: Set<Data>
        /// Resource options beyond the defaults.
        public let resourceFeatures: ResourceFeatures
    }

    /// The absolute path of the mountpoint.
    public let mountpoint: String
    /// The servers, in command-line order.
    public let servers: [Server]
    /// The mount options a mount owner must use. Not evidence that they were used.
    public static let requiredMountOptions = ["ro", "nosuid", "nodev", "default_permissions"]

    /// Parses the arguments of `mount`, `check` and `doctor`.
    /// `ENDPOINT MOUNTPOINT [options]` or `MOUNTPOINT --server NAME ENDPOINT [options] ...`.
    /// No implicit environment lookup, shell parsing, endpoint probing or mount access.
    public static func parse(_ args: [String]) throws -> Self {
        guard args.count <= 1024 else { throw PlanError.limitExceeded }
        var total = 0
        for arg in args {
            let count = arg.utf8.count
            guard count <= 16_384, count <= 262_144 - total else { throw PlanError.limitExceeded }
            total += count
        }
        guard args.count >= 2 else { throw PlanError.invalidSyntax }
        if args[1] == "--server" {
            let mountpoint = try checkedPath(args[0], error: .invalidMountpoint)
            var index = 1
            var servers: [Server] = [], names: Set<String> = []
            while index < args.count {
                guard servers.count < 16 else { throw PlanError.limitExceeded }
                guard args[index] == "--server", index + 2 < args.count else { throw PlanError.invalidSyntax }
                let name = args[index + 1], endpoint = args[index + 2]
                guard validServerName(name) else { throw PlanError.invalidServerName }
                guard names.insert(name).inserted else { throw PlanError.duplicateServer }
                index += 3
                let start = index
                while index < args.count && args[index] != "--server" { index += 1 }
                servers.append(try server(name: name, endpoint: endpoint, options: args[start..<index], commandMarker: "--command"))
            }
            return Self(mountpoint: mountpoint, servers: servers)
        }
        let mountpoint = try checkedPath(args[1], error: .invalidMountpoint)
        let item = try server(name: "default", endpoint: args[0], options: args.dropFirst(2), commandMarker: "--")
        return Self(mountpoint: mountpoint, servers: [item])
    }

    private static func validServerName(_ value: String) -> Bool {
        (1...64).contains(value.utf8.count) && value.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private static func checkedPath(_ value: String, error: PlanError) throws -> String {
        guard value.utf8.count <= 4096, value.hasPrefix("/"), !value.utf8.contains(where: { $0 < 32 || $0 == 127 }) else { throw error }
        let components = value.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw error }
        return value
    }

    private static func validEnvironmentName(_ value: String) -> Bool {
        let bytes = value.utf8
        func letter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) || byte == 95 }
        guard let first = bytes.first, bytes.count <= 128, letter(first) else { return false }
        return bytes.dropFirst().allSatisfy { letter($0) || (48...57).contains($0) }
    }

    private static func server(name: String, endpoint: String, options: ArraySlice<String>, commandMarker: String) throws -> Server {
        var resources = false, skills = false, tools = false, executable = false
        var allowed: Set<Data> = [], seen: Set<String> = []
        var bearer: String?, argv: [String]?
        var features = ResourceFeatures(), watched = Set<Data>(), bound = Set<Data>()
        var i = options.startIndex
        while i < options.endIndex {
            let flag = options[i]
            i += 1
            if flag == commandMarker {
                argv = Array(options[i...]); break
            }
            if !["--allow-tool", "--watch-resource", "--bind-template"].contains(flag), !seen.insert(flag).inserted { throw PlanError.duplicateOption }
            switch flag {
            case "--resources": resources = true
            case "--resource-contents", "--resource-envelope":
                guard features.representation == .exactSingle else { throw PlanError.invalidResourcePolicy }
                features.representation = flag == "--resource-envelope" ? .validatedEnvelope : .orderedContents
            case "--watch-catalog": features.watchCatalog = true
            case "--watch-resource":
                guard i < options.endIndex else { throw PlanError.invalidResourcePolicy }
                let uri = options[i]; i += 1
                let key = Data(uri.utf8)
                guard !uri.hasPrefix("--"), !key.isEmpty, key.count <= 3000,
                      !key.contains(where: { $0 < 32 || $0 == 127 }), watched.count < 64,
                      watched.insert(key).inserted else { throw PlanError.invalidResourcePolicy }
                features.watchURIs.append(uri)
            case "--cache-ms":
                guard i < options.endIndex, options[i].utf8.allSatisfy({ (48...57).contains($0) }),
                      let value = Int64(options[i]), (1...30_000).contains(value) else { throw PlanError.invalidResourcePolicy }
                i += 1; features.cacheMilliseconds = value
            case "--dynamic-skills": features.dynamicSkills = true
            case "--bind-template":
                // One full-path-segment variable in this CLI profile. Programmatic
                // callers can use the existing multi-variable grant API.
                guard options.endIndex - i >= 4, features.bindings.count < 64 else { throw PlanError.invalidResourcePolicy }
                let template = options[i], uri = options[i+1], variable = options[i+2], value = options[i+3]; i += 4
                guard !template.hasPrefix("--"), !uri.hasPrefix("--"), !variable.hasPrefix("--"),
                      (1...3000).contains(template.utf8.count), (1...3000).contains(uri.utf8.count),
                      (1...64).contains(variable.utf8.count), (1...1024).contains(value.utf8.count),
                      [template,uri,variable,value].allSatisfy({ !$0.utf8.contains(0) }),
                      bound.insert(Data(uri.utf8)).inserted else { throw PlanError.invalidResourcePolicy }
                features.bindings.append(.init(template: template, uri: uri, variable: variable, value: value))
            case "--skills": skills = true
            case "--tools": tools = true
            case "--execute-tools": executable = true
            case "--allow-tool":
                guard i < options.endIndex else { throw PlanError.invalidToolPolicy }
                let value = options[i]; i += 1
                let bytes = Data(value.utf8)
                guard !value.hasPrefix("--"), !bytes.isEmpty, bytes.count <= 4096,
                      !bytes.contains(where: { $0 < 32 || $0 == 127 }), allowed.count < 256 else { throw PlanError.invalidToolPolicy }
                guard allowed.insert(bytes).inserted else { throw PlanError.duplicateOption }
            case "--bearer-token-env":
                guard i < options.endIndex, validEnvironmentName(options[i]) else { throw PlanError.invalidCredentialReference }
                bearer = options[i]; i += 1
            default: throw PlanError.invalidSyntax
            }
        }
        guard executable ? (tools && !allowed.isEmpty) : allowed.isEmpty else { throw PlanError.invalidToolPolicy }
        guard (!features.dynamicSkills || skills),
              (resources || (features.representation == .exactSingle && features.bindings.isEmpty && features.watchURIs.isEmpty && !features.watchCatalog && features.cacheMilliseconds == nil)),
              (features.cacheMilliseconds == nil || (!features.watchURIs.isEmpty && features.representation == .exactSingle)) else {
            throw PlanError.invalidResourcePolicy
        }
        let admittedEndpoint: Server.Endpoint
        if endpoint == "stdio://" {
            guard features.isDefault else { throw PlanError.invalidResourcePolicy }
            guard bearer == nil else { throw PlanError.invalidCredentialReference }
            guard let argv, let program = argv.first, argv.count <= 256,
                  argv.allSatisfy({ !$0.utf8.contains(0) }) else { throw PlanError.invalidCommand }
            _ = try checkedPath(program, error: .invalidCommand)
            admittedEndpoint = .stdio(argv: argv)
        } else {
            guard argv == nil else { throw PlanError.invalidCommand }
            guard endpoint.utf8.count <= 4096, endpoint.utf8.allSatisfy({ (33...126).contains($0) && $0 != 92 }),
                  let url = URLComponents(string: endpoint), let scheme = url.scheme,
                  scheme == "https" || scheme == "http", endpoint.hasPrefix(scheme + "://"),
                  let host = url.host, !host.isEmpty, host.utf8.allSatisfy({ (33...126).contains($0) && $0 != 37 }),
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                  url.port.map({ (1...65535).contains($0) }) ?? true, url.url != nil else { throw PlanError.invalidEndpoint }
            guard bearer == nil || scheme == "https" else { throw PlanError.invalidCredentialReference }
            admittedEndpoint = .http(url: endpoint, bearerTokenEnvironment: bearer)
        }
        return Server(name: name, endpoint: admittedEndpoint, resources: resources, skills: skills,
                      tools: tools, executableTools: executable, allowedTools: allowed, resourceFeatures: features)
    }
}
