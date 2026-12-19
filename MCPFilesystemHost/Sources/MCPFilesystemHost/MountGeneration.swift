// SPDX-License-Identifier: Apache-2.0
import Foundation

/// A factory transfers exclusive ownership only on successful return. On throw,
/// the factory must have retired/joined anything it partially acquired. The
/// terminal monitor, if supplied, must latch terminal events and be cancellable.
/// Close must retire the actual session and join its owned workers, even on a
/// cancelled caller. A lease identifier detects reuse of this value, not aliasing
/// of an underlying client wrapped in distinct leases.
public struct OwnedServer<Projection: Sendable>: Sendable {
    fileprivate let identity = UUID()
    fileprivate let discover: @Sendable () async throws -> Projection
    fileprivate let monitor: (@Sendable () async throws -> Void)?
    fileprivate let additionalMonitors: [@Sendable () async throws -> Void]
    fileprivate let close: @Sendable () async throws -> Void

    public init(discover: @escaping @Sendable () async throws -> Projection,
                monitor: (@Sendable () async throws -> Void)? = nil,
                additionalMonitors: [@Sendable () async throws -> Void] = [],
                close: @escaping @Sendable () async throws -> Void) {
        self.discover = discover; self.monitor = monitor; self.additionalMonitors = additionalMonitors; self.close = close
    }
}

/// The assembler returns an unpublished, owned view. It must clean up on throw.
/// Serve must not republish after retirement. Retire stops ingress and invalidates
/// the view, even if serve has not started yet; it must not wait for serve or
/// session closure. Serve and monitors must terminate on cancellation or after
/// their owner is retired. Finalize runs only after supervised tasks join and
/// is responsible for any remaining mount-owner cleanup, including safe unmount.
/// It must verify actual mount identity before touching a mounted filesystem.
public struct OwnedMount: Sendable {
    fileprivate let serve: @Sendable () async throws -> Void
    fileprivate let retire: @Sendable () async throws -> Void
    fileprivate let finalize: @Sendable () async throws -> Void

    public init(serve: @escaping @Sendable () async throws -> Void,
                retire: @escaping @Sendable () async throws -> Void,
                finalize: @escaping @Sendable () async throws -> Void) {
        self.serve = serve; self.retire = retire; self.finalize = finalize
    }
}

public enum MountStop: Equatable, Sendable {
    case finished, cancelled, alreadyUsed
    case acquireFailed(Int), duplicateLease(Int), discoveryFailed(Int), prepareFailed
    case serveFailed, sessionEnded(Int), monitorFailed(Int)
}

public enum MountCleanupFailure: Equatable, Sendable {
    case retire, close(Int), finalize
}

/// Deliberately excludes endpoint strings, credentials and arbitrary error text.
/// Counts are stage receipts, not proof of kernel mount or remote rollback.
public struct MountRunReceipt: Equatable, Sendable {
    public let stop: MountStop
    public let acquired: Int, discovered: Int
    public let prepared: Bool, serveScheduled: Bool
    public let retired: Bool, closed: Int, finalized: Bool
    public let cleanupFailures: [MountCleanupFailure]
    public var cleanCompletion: Bool {
        stop == .finished && retired && finalized && closed == acquired && cleanupFailures.isEmpty
    }
}

/// Exactly one attempt per generation; no implicit reconnect or replay. Acquired
/// sessions are tracked before checking cancellation. Discovery of every server
/// must finish before assembling a view; it is not exposed during discovery.
public actor MountGeneration {
    private var used = false
    public init() {}

    public func run<P: Sendable>(plan: MountPlan,
        acquire: @Sendable (MountPlan.Server) async throws -> OwnedServer<P>,
        prepare: @Sendable (MountPlan, [P]) async throws -> OwnedMount
    ) async -> MountRunReceipt {
        guard !used else {
            return .init(stop: .alreadyUsed, acquired: 0, discovered: 0,
                         prepared: false, serveScheduled: false, retired: false,
                         closed: 0, finalized: false, cleanupFailures: [])
        }
        used = true
        var sessions: [OwnedServer<P>] = [], projections: [P] = []
        var identities: Set<UUID> = []
        var mount: OwnedMount?
        var stage: MountStop = .cancelled
        do {
            try Task.checkCancellation()
            for (index, server) in plan.servers.enumerated() {
                stage = .acquireFailed(index)
                let session = try await acquire(server)
                guard identities.insert(session.identity).inserted else {
                    return await Self.finish(.duplicateLease(index), sessions, projections.count, mount)
                }
                sessions.append(session)
                try Task.checkCancellation()
                stage = .discoveryFailed(index)
                let projection = try await session.discover()
                projections.append(projection)
                try Task.checkCancellation()
            }
            stage = .prepareFailed
            let view = try await prepare(plan, projections)
            mount = view
            try Task.checkCancellation()
            return await Self.supervise(view, sessions, projections.count)
        } catch {
            return await Self.finish(Task.isCancelled ? .cancelled : stage, sessions, projections.count, mount)
        }
    }

    private struct Cleanup: Sendable {
        var retired = false, closed = 0, finalized = false
        var failures: [MountCleanupFailure] = []
    }

    /// Cancellation shielding is intentional, but this is not fire-and-forget:
    /// the task is awaited, including on failure. No hard timeout is claimed for
    /// a noncooperative adapter. Each closer is attempted once in reverse order.
    private static func cleanup<P: Sendable>(_ sessions: [OwnedServer<P>], _ mount: OwnedMount?) async -> Cleanup {
        await Task.detached {
            var result = Cleanup()
            if let mount {
                do { try await mount.retire(); result.retired = true }
                catch { result.failures.append(.retire) }
            }
            for (index, session) in sessions.enumerated().reversed() {
                do { try await session.close(); result.closed += 1 }
                catch { result.failures.append(.close(index)) }
            }
            return result
        }.value
    }

    private static func finalize(_ mount: OwnedMount?, _ cleanup: Cleanup) async -> Cleanup {
        guard let mount else { return cleanup }
        return await Task.detached {
            var result = cleanup
            do { try await mount.finalize(); result.finalized = true }
            catch { result.failures.append(.finalize) }
            return result
        }.value
    }

    private static func finish<P: Sendable>(_ reason: MountStop, _ sessions: [OwnedServer<P>],
                                             _ discovered: Int, _ mount: OwnedMount?) async -> MountRunReceipt {
        let preJoin = await cleanup(sessions, mount)
        let c = await finalize(mount, preJoin)
        return .init(stop: reason, acquired: sessions.count, discovered: discovered,
                     prepared: mount != nil, serveScheduled: false, retired: c.retired,
                     closed: c.closed, finalized: c.finalized, cleanupFailures: c.failures)
    }

    private static func supervise<P: Sendable>(_ mount: OwnedMount, _ sessions: [OwnedServer<P>],
                                                _ discovered: Int) async -> MountRunReceipt {
        await withTaskGroup(of: MountStop.self) { group in
            group.addTask {
                do {
                    try Task.checkCancellation()
                    try await mount.serve()
                    return Task.isCancelled ? .cancelled : .finished
                } catch { return Task.isCancelled ? .cancelled : .serveFailed }
            }
            for (index, session) in sessions.enumerated() {
                // Independent supervised tasks: a failed notification stream
                // can trigger retirement without first waiting for the transport
                // monitor (or vice versa). All join before mount finalization.
                let monitors = [session.monitor].compactMap { $0 } + session.additionalMonitors
                for monitor in monitors {
                    group.addTask {
                        do {
                            try Task.checkCancellation()
                            try await monitor()
                            return Task.isCancelled ? .cancelled : .sessionEnded(index)
                        } catch { return Task.isCancelled ? .cancelled : .monitorFailed(index) }
                    }
                }
            }
            // Wake the supervisor on parent cancellation even if serve is
            // awaiting an owned resource which must first be retired/closed.
            group.addTask {
                do {
                    while true { try await Task.sleep(for: .seconds(3600)) }
                } catch { return .cancelled }
            }
            let first = await group.next() ?? .serveFailed
            let reason: MountStop = Task.isCancelled ? .cancelled : first
            group.cancelAll()
            let preJoin = await cleanup(sessions, mount)
            await group.waitForAll()
            let c = await finalize(mount, preJoin)
            return .init(stop: reason, acquired: sessions.count, discovered: discovered,
                         prepared: true, serveScheduled: true, retired: c.retired,
                         closed: c.closed, finalized: c.finalized, cleanupFailures: c.failures)
        }
    }
}
