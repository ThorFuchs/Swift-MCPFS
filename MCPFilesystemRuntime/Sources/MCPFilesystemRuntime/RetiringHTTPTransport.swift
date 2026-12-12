// SPDX-License-Identifier: Apache-2.0
import Foundation
import MCPClient
import MCPFilesystemHost

/// Delegates the original request, frames, and mirroring to the SDK transport.
/// No protocol interpretation or retry. A non-cancelled exchange failure
/// retires this local authority; ordinary request cancellation does not.
struct RetiringHTTPTransport: ClientTransport {
    let base: any ClientTransport
    let terminal: SessionTerminal

    var mirrorsToolParameters: Bool { base.mirrorsToolParameters }

    func exchange(_ request: OutgoingRequest,
                  receive: @escaping @Sendable (Data) async throws -> Void) async throws {
        try await terminal.requireOpen()
        do {
            try await base.exchange(request) { frame in
                try await terminal.requireOpen()
                try await receive(frame)
                try await terminal.requireOpen()
            }
            try await terminal.requireOpen()
        } catch {
            if !Task.isCancelled { await terminal.retire() }
            throw error
        }
    }
}
