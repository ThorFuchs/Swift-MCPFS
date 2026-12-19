// SPDX-License-Identifier: Apache-2.0
import Foundation
import MCP
import MCPFilesystemHost

/// Wraps the mount's HTTP transport and latches its ``MCPFilesystemHost/SessionTerminal``.
///
/// Frames pass through unchanged: no protocol interpretation, no retry. A
/// send that fails for any reason other than cancellation, an inbound stream
/// that fails, and an inbound stream that ends all retire the terminal, which
/// retires the whole mount generation. Once retired, nothing more is sent and
/// no further frame is delivered.
actor RetiringHTTPTransport: TransportWrapper {
    nonisolated let wrapped: any Transport
    let terminal: SessionTerminal

    init(base: any Transport, terminal: SessionTerminal) {
        self.wrapped = base
        self.terminal = terminal
    }

    func connect() async throws {
        try await terminal.requireOpen()
        try await wrapped.connect()
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        try await terminal.requireOpen()
        do {
            try await wrapped.send(data, options: options)
            try await terminal.requireOpen()
        } catch {
            if !(error is CancellationError) && !Task.isCancelled { await terminal.retire() }
            throw error
        }
    }

    func receive() async -> AsyncThrowingStream<Data, Swift.Error> {
        let base = await wrapped.receive()
        let terminal = self.terminal
        let (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        let pump = Task {
            do {
                for try await frame in base {
                    try await terminal.requireOpen()
                    continuation.yield(frame)
                }
                await terminal.retire()
                continuation.finish()
            } catch {
                await terminal.retire()
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in pump.cancel() }
        return stream
    }
}
