// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Configuration admission only. No path, network, credential or process access.
public enum PlanError: String, Error, Equatable, Sendable {
    case invalidSyntax, limitExceeded, invalidMountpoint, invalidServerName
    case duplicateServer, invalidEndpoint, invalidCommand, invalidCredentialReference
    case invalidToolPolicy, duplicateOption
}

public struct MountPlan: Sendable {
    public struct Server: Sendable {
        public enum Endpoint: Sendable {
            case http(url: String, bearerTokenEnvironment: String?)
            case stdio(argv: [String])
        }
        public let name: String
        public let endpoint: Endpoint
        public let resources: Bool
        public let skills: Bool
        public let tools: Bool
        public let executableTools: Bool
        public let allowedTools: Set<Data>
    }

    public let mountpoint: String
    public let servers: [Server]
    /// A required future host contract, not evidence that these options were mounted.
    public static let requiredMountOptions = ["ro", "nosuid", "nodev", "default_permissions"]

    /// Same argument shape for future `mount` and current side-effect-free `check`.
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
        var i = options.startIndex
        while i < options.endIndex {
            let flag = options[i]
            i += 1
            if flag == commandMarker {
                argv = Array(options[i...]); break
            }
            if flag != "--allow-tool", !seen.insert(flag).inserted { throw PlanError.duplicateOption }
            switch flag {
            case "--resources": resources = true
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
        let admittedEndpoint: Server.Endpoint
        if endpoint == "stdio://" {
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
                      tools: tools, executableTools: executable, allowedTools: allowed)
    }
}
