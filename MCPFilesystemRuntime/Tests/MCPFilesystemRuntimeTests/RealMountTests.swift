// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import Testing
import MCP
import MCPFilesystemHost
import MCPFilesystemLinux
import MCPFilesystemMountBroker
@testable import MCPFilesystemRuntime

// End-to-end through the kernel: the mount broker mounts with the trusted
// fusermount3 helper, the runtime serves an official MCP server over HTTP,
// and the mounted catalog is read with ordinary system calls.
//
// These tests need what a real user of `swift-mcpfs-native mount` needs: a
// non-root user, read/write access to /dev/fuse and a trusted setuid
// /usr/bin/fusermount3. The mount broker also refuses a mountpoint whose
// parent mount propagates mounts (systemd mounts `/` shared), so on an ordinary
// host they run inside a private mount namespace; see CONTRIBUTING.md. They are
// skipped elsewhere (for example as root in a container). CI runs them on
// GitHub-hosted Ubuntu runners.

enum RealMount {
    static var available: Bool { missing == nil }

    /// Why the real-mount tests cannot run here, or nil when they can.
    static var missing: String? {
        if geteuid() == 0 { return "runs as root; the broker needs a non-root user" }
        if access("/dev/fuse", R_OK | W_OK) != 0 { return "no read/write access to /dev/fuse" }
        if access("/usr/bin/fusermount3", X_OK) != 0 { return "no /usr/bin/fusermount3 (install fuse3)" }
        if temporaryDirectoryPropagates {
            return "the temporary directory's mount propagates (shared); run inside "
                + "`unshare --mount --propagation private`, see CONTRIBUTING.md"
        }
        return nil
    }

    /// Whether the mount holding the temporary directory is shared or a slave
    /// of another mount, which the broker refuses as a mountpoint's parent.
    static var temporaryDirectoryPropagates: Bool {
        guard let table = try? String(contentsOfFile: "/proc/self/mountinfo", encoding: .utf8) else { return false }
        let directory = (NSTemporaryDirectory() as NSString).resolvingSymlinksInPath
        var best: (path: String, propagates: Bool)?
        for line in table.split(separator: "\n") {
            let fields = line.split(separator: " ").map(String.init)
            guard fields.count > 6, let dash = fields.firstIndex(of: "-") else { continue }
            let path = fields[4]
            guard directory == path || directory.hasPrefix(path == "/" ? "/" : path + "/") else { continue }
            let optional = fields[6..<dash]
            let propagates = optional.contains {
                $0.hasPrefix("shared:") || $0.hasPrefix("master:") || $0.hasPrefix("propagate_from:")
            }
            if best == nil || path.count >= best!.path.count { best = (path, propagates) }
        }
        return best?.propagates ?? false
    }

    /// A fresh owner-private mountpoint inside an owner-private directory.
    static func mountpoint() throws -> String {
        let directory = NSTemporaryDirectory().hasSuffix("/") ? String(NSTemporaryDirectory().dropLast()) : NSTemporaryDirectory()
        var template = Array((directory + "/mcpfs-mount-XXXXXX").utf8CString)
        let base: String? = template.withUnsafeMutableBufferPointer { buffer in
            mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
        }
        guard let base else { throw WitnessFailure.socket }
        let path = base + "/mnt"
        guard mkdir(path, 0o700) == 0 else { throw WitnessFailure.socket }
        return path
    }

    static func remove(_ mountpoint: String) {
        _ = rmdir(mountpoint)
        _ = rmdir((mountpoint as NSString).deletingLastPathComponent)
    }
}

/// Runs blocking system calls on a thread outside the cooperative pool, which
/// serves the FUSE requests that those calls cause.
private func blocking<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        Thread.detachNewThread { continuation.resume(with: Result { try body() }) }
    }
}

private func contents(_ path: String) throws -> Data {
    let fd = open(path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { throw LinuxFailure(errno) }
    defer { _ = close(fd) }
    var result = Data(), buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let count = read(fd, &buffer, buffer.count)
        guard count >= 0 else { throw LinuxFailure(errno) }
        if count == 0 { return result }
        result.append(contentsOf: buffer[0..<count])
    }
}

@Suite(.serialized, .enabled(if: RealMount.available, "needs a non-root user, /dev/fuse, fusermount3 and a private mount namespace"))
struct RealMountTests {
    @Test func brokerMountServesTheCatalogAndUnmounts() async throws {
        let witness = Witness()
        let mountpoint = try RealMount.mountpoint()
        defer { RealMount.remove(mountpoint) }
        try await withHTTP(witness) { endpoint, _ in
            let plan = try MountPlan.parse([endpoint, mountpoint, "--resources", "--tools"])
            let broker = try LinuxMountBroker(plan: plan)
            let worker = Task {
                try await LinuxHTTPMountRuntime.run(plan: plan, credential: { _ in nil }, mountOwner: { _ in
                    let handoff = try await broker.acquire()
                    return LinuxMountHandoff(descriptor: handoff.descriptor, finalize: handoff.finalize)
                })
            }
            do {
                // Wait for the mount to appear.
                var catalog: MountedSearchResult?
                for _ in 0..<500 {
                    catalog = try? await blocking { try MountedCatalog.search(root: mountpoint, query: "") }
                    if catalog != nil { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let entries = try #require(catalog).entries
                #expect(Set(entries.map(\.kind)) == [.resource, .tool])
                let resource = try #require(entries.first { $0.kind == .resource })
                let tool = try #require(entries.first { $0.kind == .tool })
                #expect(resource.remoteKey == "resource://demo/text" && resource.origin == "default")
                #expect(tool.remoteKey == "run" && tool.toolHelpAvailable)

                // Metadata never reads a resource or calls a tool.
                #expect(await witness.counts()[0...1] == [0, 0])
                let inspected = try await blocking { try MountedCatalog.inspect(path: resource.path) }
                #expect(inspected == resource)
                let help = try await blocking { try MountedCatalog.toolHelp(path: tool.path) }
                #expect(String(decoding: help, as: UTF8.self).contains("run"))
                let found = try await blocking {
                    try MountedCatalog.search(root: mountpoint, query: "run", kinds: [.tool], limit: 1)
                }
                #expect(found.entries == [tool] && !found.truncated)
                #expect(await witness.counts()[0...1] == [0, 0])

                // Reading the file reads the resource once.
                let bytes = try await blocking { try contents(resource.path) }
                #expect(String(decoding: bytes, as: UTF8.self) == "Hello MCPFS")
                #expect(await witness.counts()[0] == 1)

                // The broker refuses executable tools, so the tool file is not runnable.
                await #expect(throws: ToolCommandFailure.self) {
                    try await blocking { try ToolCommand.invoke(path: tool.path, arguments: Data("{}".utf8)) }
                }
                #expect(await witness.counts()[1] == 0)
            } catch {
                worker.cancel(); _ = await worker.result; throw error
            }
            worker.cancel()
            let receipt = try await worker.value
            #expect(receipt.stop == .cancelled)
            #expect(receipt.prepared && receipt.retired && receipt.finalized)
            #expect(receipt.closed == receipt.acquired && receipt.cleanupFailures.isEmpty)
            #expect(await broker.failure == nil)
            // Unmounted: the mountpoint is an empty directory again.
            #expect(try FileManager.default.contentsOfDirectory(atPath: mountpoint).isEmpty)
            #expect(throws: MountedCatalogError.self) { try MountedCatalog.search(root: mountpoint, query: "") }
        }
    }

    /// Resource options from the command line: a template grant, a watched
    /// and cached resource, and a catalog watch that ends the generation.
    @Test func watchedResourcesThroughTheKernel() async throws {
        let witness = Witness()
        let mountpoint = try RealMount.mountpoint()
        defer { RealMount.remove(mountpoint) }
        var options = FixtureOptions(); options.p03 = true; options.dCache = true
        try await withHTTP(witness, options) { endpoint, registry in
            let text = "resource://demo/text"
            let plan = try MountPlan.parse([endpoint, mountpoint, "--resources", "--watch-resource", text,
                "--cache-ms", "30000", "--watch-catalog",
                "--bind-template", "resource://demo/items/{id}", "resource://demo/items/a", "id", "a"])
            let broker = try LinuxMountBroker(plan: plan)
            let worker = Task {
                try await LinuxHTTPMountRuntime.run(plan: plan, credential: { _ in nil }, mountOwner: { _ in
                    let handoff = try await broker.acquire()
                    return LinuxMountHandoff(descriptor: handoff.descriptor, finalize: handoff.finalize)
                })
            }
            do {
                var catalog: MountedSearchResult?
                for _ in 0..<500 {
                    catalog = try? await blocking { try MountedCatalog.search(root: mountpoint, query: "") }
                    if catalog != nil { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let entries = try #require(catalog).entries
                let watched = try #require(entries.first { $0.remoteKey == text })
                let granted = try #require(entries.first { $0.remoteKey == "resource://demo/items/a" })
                #expect(try await blocking { try contents(granted.path) } == Data("concrete".utf8))

                // Cached while the watch holds: one server read for two file reads.
                // (The fixture counts every server read, so the grant read above was 1.)
                let first = try await blocking { try contents(watched.path) }
                #expect(first == Data("version 2".utf8))
                #expect(try await blocking { try contents(watched.path) } == first)
                // An update invalidates the cache; the next read is fresh.
                try await registry.notify(ResourceUpdatedNotification.message(.init(uri: text)))
                var fresh = Data()
                for _ in 0..<500 {
                    fresh = try await blocking { try contents(watched.path) }
                    if fresh != first { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(fresh == Data("version 3".utf8))
                // A catalog change ends the generation and unmounts.
                try await registry.notify(ResourceListChangedNotification.message())
            } catch {
                worker.cancel(); _ = await worker.result; throw error
            }
            let receipt = try await worker.value
            #expect(receipt.stop == .monitorFailed(0))
            #expect(receipt.retired && receipt.finalized && receipt.cleanupFailures.isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: mountpoint).isEmpty)
        }
    }

    @Test func brokerMountsOnceAndRefusesExecutableTools() async throws {
        let mountpoint = try RealMount.mountpoint()
        defer { RealMount.remove(mountpoint) }
        let executable = try MountPlan.parse(["http://127.0.0.1:1/mcp", mountpoint, "--tools", "--execute-tools",
                                              "--allow-tool", "run"])
        #expect(throws: MountBrokerError.unsupportedPlan) { try LinuxMountBroker(plan: executable) }

        let plan = try MountPlan.parse(["http://127.0.0.1:1/mcp", mountpoint, "--resources"])
        let broker = try LinuxMountBroker(plan: plan)
        let handoff = try await broker.acquire()
        await #expect(throws: MountBrokerError.alreadyUsed) { try await broker.acquire() }
        // While mounted, a second broker for the same mountpoint is refused.
        #expect(throws: MountBrokerError.alreadyMounted) { try LinuxMountBroker(plan: plan) }
        try handoff.descriptor.closeIfUnconsumed()
        try await handoff.finalize()
        await #expect(throws: MountBrokerError.alreadyUsed) { try await handoff.finalize() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: mountpoint).isEmpty)
    }

    @Test func brokerRefusesUnsafeMountpoints() throws {
        let mountpoint = try RealMount.mountpoint()
        defer { RealMount.remove(mountpoint) }
        // A world-readable mountpoint is not private.
        #expect(chmod(mountpoint, 0o755) == 0)
        let plan = try MountPlan.parse(["http://127.0.0.1:1/mcp", mountpoint, "--resources"])
        #expect(throws: MountBrokerError.self) { try LinuxMountBroker(plan: plan) }
        #expect(chmod(mountpoint, 0o700) == 0)
        // A symbolic link is never followed.
        let link = mountpoint + "-link"
        #expect(symlink(mountpoint, link) == 0)
        defer { _ = unlink(link) }
        let linked = try MountPlan.parse(["http://127.0.0.1:1/mcp", link, "--resources"])
        #expect(throws: MountBrokerError.self) { try LinuxMountBroker(plan: linked) }
    }
}

/// CI sets MCPFS_REQUIRE_REAL_MOUNT=1 in the job meant to mount, so the
/// real-mount suite can never be skipped there unnoticed.
@Test func realMountIsAvailableWhenRequired() {
    if ProcessInfo.processInfo.environment["MCPFS_REQUIRE_REAL_MOUNT"] == "1" {
        #expect(RealMount.missing == nil, "real-mount tests required but cannot run: \(RealMount.missing ?? "")")
    }
}
