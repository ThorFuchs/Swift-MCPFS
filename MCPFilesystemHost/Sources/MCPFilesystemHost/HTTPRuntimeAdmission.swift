// SPDX-License-Identifier: Apache-2.0
import Foundation

/// This slice admits HTTPS and literal loopback HTTP only. All other transports
/// fail before credentials are read or a session is constructed.
/// An `Int` is the index of the refused server in the plan.
public enum HTTPRuntimeAdmissionError: Error, Equatable, Sendable {
    /// The server uses STDIO, which this runtime does not admit.
    case stdioNotAdmitted(Int)
    /// The server uses plain HTTP to a host other than literal loopback.
    case cleartextNotAdmitted(Int)
    /// The endpoint URL is not acceptable.
    case invalidEndpoint(Int)
    /// Two servers name the same credential reference.
    case sharedCredentialReference(Int)
    /// The credential reference resolved to nothing.
    case missingCredential(Int)
    /// The credential is empty or not a valid bearer token.
    case invalidCredential(Int)
    /// Two servers resolved to the same credential value.
    case sharedCredentialValue(Int)
}

/// One admitted HTTP server, with its credential resolved. Its descriptions
/// are redacted so the credential never reaches a log.
public struct HTTPRuntimeServer: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The server's mount name.
    public let name: String
    /// The admitted MCP endpoint URL.
    public let endpoint: URL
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
    private let bearer: String?

    fileprivate init(server: MountPlan.Server, endpoint: URL, bearer: String?) {
        name = server.name; self.endpoint = endpoint
        resources = server.resources; skills = server.skills; tools = server.tools
        executableTools = server.executableTools; allowedTools = server.allowedTools
        self.bearer = bearer
    }

    /// Fixed for the entire dedicated session. Never print these headers.
    public func authorizationHeaders() -> [(name: String, value: String)] {
        guard let bearer else { return [] }
        return [("Authorization", "Bearer " + bearer)]
    }

    /// Always `HTTPRuntimeServer(redacted)`.
    public var description: String { "HTTPRuntimeServer(redacted)" }
    /// Always `HTTPRuntimeServer(redacted)`.
    public var debugDescription: String { description }
}

/// Admits the HTTP servers of a plan and resolves their credentials.
public enum HTTPRuntimeAdmission {
    /// Validate every server first, then resolve only explicit, distinct credential
    /// references once. No process spawn, DNS, HTTP or implicit credential source.
    public static func admit(_ plan: MountPlan,
                             credential: (String) -> String?) throws -> [HTTPRuntimeServer] {
        var endpoints: [(MountPlan.Server, URL, String?)] = []
        var references: Set<String> = []
        for (index, server) in plan.servers.enumerated() {
            guard case .http(let raw, let reference) = server.endpoint else {
                throw HTTPRuntimeAdmissionError.stdioNotAdmitted(index)
            }
            guard let url = URL(string: raw), let scheme = url.scheme,
                  let host = URLComponents(string: raw)?.host else {
                throw HTTPRuntimeAdmissionError.invalidEndpoint(index)
            }
            let authority = raw.dropFirst(scheme.utf8.count + 3).prefix(while: { $0 != "/" })
            guard !authority.contains("%"), !authority.hasSuffix(":") else {
                throw HTTPRuntimeAdmissionError.invalidEndpoint(index)
            }
            if scheme == "http" {
                // No DNS-based localhost assumption, alternate numeric notation,
                // mapped IPv6, or credential over plain HTTP.
                let literal = ["127.0.0.1", "[::1]"].contains { address in
                    authority == address || authority.hasPrefix(address + ":")
                }
                guard literal, ["127.0.0.1", "[::1]", "::1"].contains(host), reference == nil else {
                    throw HTTPRuntimeAdmissionError.cleartextNotAdmitted(index)
                }
            } else if scheme != "https" {
                throw HTTPRuntimeAdmissionError.invalidEndpoint(index)
            }
            if let reference, !references.insert(reference).inserted {
                throw HTTPRuntimeAdmissionError.sharedCredentialReference(index)
            }
            endpoints.append((server, url, reference))
        }
        var result: [HTTPRuntimeServer] = [], values: Set<Data> = []
        for (index, item) in endpoints.enumerated() {
            let (server, url, reference) = item
            var token: String?
            if let reference {
                guard let value = credential(reference) else {
                    throw HTTPRuntimeAdmissionError.missingCredential(index)
                }
                guard validBearer(value) else { throw HTTPRuntimeAdmissionError.invalidCredential(index) }
                guard values.insert(Data(value.utf8)).inserted else {
                    throw HTTPRuntimeAdmissionError.sharedCredentialValue(index)
                }
                token = value
            }
            result.append(.init(server: server, endpoint: url, bearer: token))
        }
        return result
    }

    /// RFC 6750 b64token, bounded, no whitespace/control/header injection.
    private static func validBearer(_ value: String) -> Bool {
        let bytes = value.utf8
        guard (1...4096).contains(bytes.count) else { return false }
        var payload = false, padding = false
        for byte in bytes {
            if byte == 61 {
                guard payload else { return false }; padding = true; continue
            }
            guard !padding, (65...90).contains(byte) || (97...122).contains(byte) ||
                  (48...57).contains(byte) || [UInt8(45), 46, 95, 126, 43, 47].contains(byte) else { return false }
            payload = true
        }
        return payload
    }
}
