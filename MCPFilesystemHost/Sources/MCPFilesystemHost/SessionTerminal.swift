// SPDX-License-Identifier: Apache-2.0

public enum SessionTerminalError: Error, Equatable, Sendable {
    case retired, monitorAlreadyUsed, unexpectedMonitorEnd
}

/// One latched retirement and one cancellation-cooperative terminal observer.
/// A check admits a caller at that instant; it cannot roll back an already
/// admitted external request. The actual owner must also close its transport.
public actor SessionTerminal {
    private let events: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private var retired = false, monitored = false

    public init() {
        (events, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    public func requireOpen() throws {
        try Task.checkCancellation()
        guard !retired else { throw SessionTerminalError.retired }
    }

    public func retire() {
        guard !retired else { return }
        retired = true
        continuation.finish()
    }

    // Internal observation for a deterministic suspended-monitor test.
    var hasMonitor: Bool { monitored }

    public func wait() async throws {
        try Task.checkCancellation()
        guard !monitored else { throw SessionTerminalError.monitorAlreadyUsed }
        monitored = true
        if retired { return }
        for await _ in events {}
        try Task.checkCancellation()
        guard retired else { throw SessionTerminalError.unexpectedMonitorEnd }
    }
}
