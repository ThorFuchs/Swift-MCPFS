// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import AsyncHTTPClient
import MCPClient
import MCPHTTPClient
import MCPFilesystem
import MCPFilesystemHost
import MCPFilesystemSDK
import MCPFilesystemLinux

public enum RuntimeBindingError: Error, Equatable, Sendable {
    case privilegedIdentity, toolHelperNotAdmitted, inconsistentPlan
}

/// Transfer from an independently trusted Linux mount owner. This is custody,
/// not a proof of an authorized mount. The owner must bind the actual mount to
/// an admitted private directory, verify namespace/mount identity and options,
/// and finalize only that mount after the device driver has joined. A throwing
/// owner retains responsibility for any partial acquisition. No path-based
/// unmount fallback is provided by this library.
public struct LinuxMountHandoff: Sendable {
    public let descriptor: LinuxOwnedDescriptor
    public let finalize: @Sendable () async throws -> Void

    public init(descriptor: LinuxOwnedDescriptor,
                finalize: @escaping @Sendable () async throws -> Void) {
        self.descriptor = descriptor; self.finalize = finalize
    }
}

/// The generation supervisor owns both the original transport terminal monitor
/// and the optional resource subscription. Binding happens only after complete
/// discovery, before handoff; no independent tasks or transparent reconnect.
private actor ResourceWatchBindings {
    private var bound = false
    private var entries: [String: (SDKFilesystemBackend, VirtualFilesystem)] = [:]
    func bind(fs: VirtualFilesystem, projections: [Mount], options: [String: SDKResourceOptions]) throws {
        guard !bound else { throw RuntimeBindingError.inconsistentPlan }
        var next: [String: (SDKFilesystemBackend, VirtualFilesystem)] = [:]
        for mount in projections where options[mount.name]?.watchesResources == true {
            guard let backend = mount.backend as? SDKFilesystemBackend, next[mount.name] == nil else {
                throw RuntimeBindingError.inconsistentPlan
            }
            next[mount.name] = (backend, fs)
        }
        guard next.count == options.values.filter(\.watchesResources).count else { throw RuntimeBindingError.inconsistentPlan }
        entries = next; bound = true
    }
    func monitor(name: String) async throws {
        guard let (backend, fs) = entries[name] else { throw RuntimeBindingError.inconsistentPlan }
        // Invalidate before returning from the SDK callback. Stream termination
        // or error retires the whole generation through the outer supervisor.
        try await backend.monitorResourceChanges { change in
            switch change {
            case .updated(let uri): try await fs.invalidate(mount: name, uri: uri)
            case .invalidateAll, .catalogChanged: try await fs.invalidate(mount: name)
            }
        }
    }
}

/// Experimental binding against the public SDK and existing FUSE driver.
/// This does not implement a mount broker or install a production executable.
public enum LinuxHTTPMountRuntime {
    /// A trusted mount owner is invoked only after complete catalog discovery
    /// and view construction. Use a fresh plan/generation for recovery.
    /// `toolScripts` requires an externally admitted immutable helper identity;
    /// the existing ToolScriptProjection checks syntax, not that identity.
    public static func run(plan: MountPlan,
                           credential: @Sendable (String) -> String?,
                           toolScripts: ToolScriptProjection? = nil,
                           resourceOptions: [String: SDKResourceOptions] = [:],
                           mountOwner: @escaping @Sendable (MountPlan) async throws -> LinuxMountHandoff) async throws -> MountRunReceipt {
        guard getuid() == geteuid(), getgid() == getegid(), geteuid() != 0 else {
            throw RuntimeBindingError.privilegedIdentity
        }
        return try await runBound(plan: plan, credential: credential, toolScripts: toolScripts,
                                  channel: .device, resourceOptions: resourceOptions, mountOwner: mountOwner)
    }

    /// Internal testSocket seam for the exact same SDK -> VFS -> Linux view ->
    /// driver path. Never exposed as an alternate production device channel.
    static func runBound(plan: MountPlan,
                         credential: @Sendable (String) -> String?,
                         toolScripts: ToolScriptProjection? = nil,
                         channel: FuseDescriptorDriver.Channel,
                         resourceOptions: [String: SDKResourceOptions] = [:],
                         mountOwner: @escaping @Sendable (MountPlan) async throws -> LinuxMountHandoff) async throws -> MountRunReceipt {
        try Task.checkCancellation()
        guard toolScripts != nil || !plan.servers.contains(where: \.executableTools) else {
            throw RuntimeBindingError.toolHelperNotAdmitted
        }
        guard Set(resourceOptions.keys).isSubset(of: Set(plan.servers.map(\.name))),
              plan.servers.allSatisfy({ $0.resources || resourceOptions[$0.name]?.isDefault != false }) else {
            throw RuntimeBindingError.inconsistentPlan
        }
        let watches = ResourceWatchBindings()
        let admitted = try HTTPRuntimeAdmission.admit(plan, credential: credential)
        // Per-server catalog limits plus the existing global VFS/view limits.
        let limits = FilesystemLimits()
        let byName = Dictionary(uniqueKeysWithValues: admitted.map { ($0.name, $0) })
        let uid = geteuid(), gid = getegid()
        return await MountGeneration().run(plan: plan, acquire: { requested in
            guard let server = byName[requested.name] else { throw RuntimeBindingError.inconsistentPlan }
            let terminal = SessionTerminal()
            // Exactly one separately owned HTTP client per admitted server.
            // No shared client, redirect following, proxy or challenge handler.
            let owner = HTTPClient(configuration: .init(redirectConfiguration: .disallow, proxy: nil))
            let transport = HTTPClientTransport(endpoint: server.endpoint, client: owner,
                maximumMessageBytes: limits.toolBytes, timeout: .seconds(10),
                headers: { server.authorizationHeaders() })
            let client = Client(transport: RetiringHTTPTransport(base: transport, terminal: terminal))
            let options = resourceOptions[server.name] ?? .init()
            let policy = SDKProjectionPolicy(resources: server.resources, tools: server.tools, skills: server.skills,
                allowedTools: server.executableTools ? server.allowedTools : [], maximumPages: 128, resourceOptions: options)
            let monitors: [@Sendable () async throws -> Void] = options.watchesResources ? [
                { try await watches.monitor(name: server.name) }
            ] : []
            return OwnedServer<Mount>(discover: {
                try await SDKFilesystemBackend.discover(name: server.name, client: client, policy: policy, limits: limits)
            }, monitor: { try await terminal.wait() }, additionalMonitors: monitors, close: {
                await terminal.retire()
                try await owner.shutdown()
            })
        }, prepare: { completePlan, projections in
            let fs = try VirtualFilesystem(mounts: projections, limits: limits, layout: .merged, hashing: .sdkSHA256)
            let view: LinuxFilesystemView
            do {
                view = try await LinuxFilesystemView.create(vfs: fs, uid: uid, gid: gid,
                    maximumEntries: limits.catalogEntries, maximumCatalogBytes: limits.catalogBytes,
                    maximumHandles: limits.openHandles, maximumTransfer: limits.fileBytes,
                    toolScripts: toolScripts)
            } catch {
                await fs.shutdown(); throw error
            }
            let handoff: LinuxMountHandoff
            do {
                try await watches.bind(fs: fs, projections: projections, options: resourceOptions)
                try Task.checkCancellation()
                handoff = try await mountOwner(completePlan)
            } catch {
                await view.shutdown(); throw error
            }
            // No suspension/throw after the owner has handed off until the
            // MountGeneration has recorded this complete OwnedMount.
            return OwnedMount(serve: {
                try Task.checkCancellation()
                let fd = try handoff.descriptor.take()
                // No other throwing operation before the driver adopts fd.
                let receipt = try await FuseDescriptorDriver.serveOwned(fd, view: view, owner: uid, channel: channel)
                guard receipt.negotiated else { throw RuntimeBindingError.inconsistentPlan }
            }, retire: {
                // Generation cancels serve first. Retire a not-yet-consumed fd
                // and invalidate the view even when descriptor close fails.
                do { try handoff.descriptor.closeIfUnconsumed() }
                catch { await view.shutdown(); throw error }
                await view.shutdown()
            }, finalize: {
                try await handoff.finalize()
            })
        })
    }
}
