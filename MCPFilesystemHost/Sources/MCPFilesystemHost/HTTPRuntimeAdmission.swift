// SPDX-License-Identifier: Apache-2.0
import Foundation

/// This slice admits HTTPS and literal loopback HTTP only. All other transports
/// fail before credentials are read or a session is constructed.
public enum HTTPRuntimeAdmissionError: Error, Equatable, Sendable {
    case stdioNotAdmitted(Int), cleartextNotAdmitted(Int), invalidEndpoint(Int)
    case sharedCredentialReference(Int), missingCredential(Int), invalidCredential(Int)
    case sharedCredentialValue(Int)
}

public struct HTTPRuntimeServer: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let name: String
    public let endpoint: URL
    public let resources: Bool, skills: Bool, tools: Bool, executableTools: Bool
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

    public var description: String { "HTTPRuntimeServer(redacted)" }
    public var debugDescription: String { description }
}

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
