// SPDX-License-Identifier: Apache-2.0

/// Why a ``SessionTerminal`` refused a caller.
public enum SessionTerminalError: Error, Equatable, Sendable {
    /// The session was retired; nothing more may be sent or delivered.
    case retired
    /// ``SessionTerminal/wait()`` was already called once.
    case monitorAlreadyUsed
    /// The terminal's event stream ended without a retirement.
    case unexpectedMonitorEnd
}

/// One latched retirement and one cancellation-cooperative terminal observer.
/// A check admits a caller at that instant; it cannot roll back an already
/// admitted external request. The actual owner must also close its transport.
public actor SessionTerminal {
    private let events: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private var retired = false, monitored = false

    /// Creates an open terminal.
    public init() {
        (events, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    /// Throws unless the terminal is still open and the task is not cancelled.
    /// - Throws: `CancellationError` or ``SessionTerminalError/retired``.
    public func requireOpen() throws {
        try Task.checkCancellation()
        guard !retired else { throw SessionTerminalError.retired }
    }

    /// Retires the terminal. Idempotent; it cannot be reopened.
    public func retire() {
        guard !retired else { return }
        retired = true
        continuation.finish()
    }

    // Internal observation for a deterministic suspended-monitor test.
    var hasMonitor: Bool { monitored }

    /// Waits until the terminal is retired. Only one caller may wait.
    /// - Throws: `CancellationError` when the waiting task is cancelled, or
    ///   ``SessionTerminalError/monitorAlreadyUsed`` for a second caller.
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
