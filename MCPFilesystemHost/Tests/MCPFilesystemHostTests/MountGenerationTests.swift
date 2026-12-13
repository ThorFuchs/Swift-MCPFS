// SPDX-License-Identifier: Apache-2.0
import Testing
@testable import MCPFilesystemHost

private enum Fault: Error { case secretCanary }
private actor Journal {
    var entries: [String] = []
    func add(_ entry: String) { entries.append(entry) }
}
private actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        let pending = waiters; waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}
private func twoServers() throws -> MountPlan {
    try .parse(["/tmp/mcp", "--server", "a", "https://example.test/a",
                "--server", "b", "https://example.test/b"])
}
private func singleServer() throws -> MountPlan {
    try .parse(["https://example.test", "/tmp/mcp"])
}

@Test func publishesOnlyCompleteOrderedCatalogAndClosesInReverse() async throws {
    let journal = Journal(), generation = MountGeneration()
    let receipt = await generation.run(plan: try twoServers(), acquire: { server in
        await journal.add("acquire-" + server.name)
        return OwnedServer(discover: {
            await journal.add("discover-" + server.name); return server.name
        }, close: { await journal.add("close-" + server.name) })
    }, prepare: { _, projections in
        #expect(projections == ["a", "b"])
        await journal.add("prepare")
        return OwnedMount(serve: { await journal.add("serve") }, retire: { await journal.add("retire") }, finalize: { await journal.add("finalize") })
    })
    #expect(receipt.cleanCompletion && receipt.retired && receipt.finalized && receipt.closed == 2)
    #expect(receipt.acquired == 2 && receipt.discovered == 2 && receipt.prepared && receipt.serveScheduled)
    #expect(await journal.entries == ["acquire-a", "discover-a", "acquire-b", "discover-b", "prepare", "serve", "retire", "close-b", "close-a", "finalize"])
}

@Test(arguments: ["acquire", "discover", "prepare", "serve"])
func failsClosedAtEachStage(stage: String) async throws {
    let journal = Journal()
    let receipt = await MountGeneration().run(plan: try twoServers(), acquire: { server in
        await journal.add("acquire-" + server.name)
        if stage == "acquire" && server.name == "b" { throw Fault.secretCanary }
        return OwnedServer(discover: {
            await journal.add("discover-" + server.name)
            if stage == "discover" && server.name == "b" { throw Fault.secretCanary }
            return server.name
        }, close: { await journal.add("close-" + server.name) })
    }, prepare: { _, _ in
        await journal.add("prepare")
        if stage == "prepare" { throw Fault.secretCanary }
        return OwnedMount(serve: { await journal.add("serve"); throw Fault.secretCanary },
                          retire: { await journal.add("retire") }, finalize: { await journal.add("finalize") })
    })
    let entries = await journal.entries
    #expect(!receipt.cleanCompletion && receipt.cleanupFailures.isEmpty)
    switch stage {
    case "acquire":
        #expect(receipt.stop == .acquireFailed(1) && receipt.closed == 1 && receipt.discovered == 1)
        #expect(entries == ["acquire-a", "discover-a", "acquire-b", "close-a"])
    case "discover":
        #expect(receipt.stop == .discoveryFailed(1) && receipt.closed == 2 && receipt.discovered == 1)
        #expect(entries == ["acquire-a", "discover-a", "acquire-b", "discover-b", "close-b", "close-a"])
    case "prepare":
        #expect(receipt.stop == .prepareFailed && receipt.closed == 2 && receipt.discovered == 2 && !receipt.prepared)
        #expect(entries.suffix(3) == ["prepare", "close-b", "close-a"])
    default:
        #expect(receipt.stop == .serveFailed && receipt.retired && receipt.closed == 2)
        #expect(entries.suffix(5) == ["serve", "retire", "close-b", "close-a", "finalize"])
    }
    #expect(receipt.serveScheduled == (stage == "serve"))
}

@Test func cleanupFailuresAreSeparateAndDoNotSkipRemainingOwners() async throws {
    let journal = Journal()
    let receipt = await MountGeneration().run(plan: try twoServers(), acquire: { server in
        OwnedServer(discover: { server.name }, close: {
            await journal.add("close-" + server.name)
            if server.name == "b" { throw Fault.secretCanary }
        })
    }, prepare: { _, _ in
        OwnedMount(serve: {}, retire: { await journal.add("retire"); throw Fault.secretCanary },
                          finalize: { await journal.add("finalize"); throw Fault.secretCanary })
    })
    #expect(receipt.stop == .finished && !receipt.cleanCompletion)
    #expect(!receipt.retired && !receipt.finalized && receipt.closed == 1)
    #expect(receipt.cleanupFailures == [.retire, .close(1), .finalize])
    #expect(await journal.entries == ["retire", "close-b", "close-a", "finalize"])
}

@Test func reusedLeaseIsRejectedAndClosedOnlyOnce() async throws {
    let journal = Journal()
    let lease = OwnedServer(discover: { await journal.add("discover"); return 1 }, close: { await journal.add("close") })
    let receipt = await MountGeneration().run(plan: try twoServers(), acquire: { _ in lease }, prepare: { _, _ in
        Issue.record("must not prepare"); throw Fault.secretCanary
    })
    #expect(receipt.stop == .duplicateLease(1) && receipt.acquired == 1 && receipt.closed == 1)
    #expect(!receipt.prepared)
    #expect(await journal.entries == ["discover", "close"])
}

@Test func cancellationAfterFactoryReturnStillClosesLease() async throws {
    let entered = Gate(), release = Gate(), journal = Journal(), plan = try singleServer()
    let worker = Task {
        await MountGeneration().run(plan: plan, acquire: { _ in
            await entered.open(); await release.wait()
            return OwnedServer(discover: { Issue.record("must not discover"); return 1 }, close: {
                try Task.checkCancellation(); await journal.add("closed")
            })
        }, prepare: { _, _ in Issue.record("must not prepare"); throw Fault.secretCanary })
    }
    await entered.wait(); worker.cancel(); await release.open()
    let receipt = await worker.value
    #expect(receipt.stop == .cancelled && receipt.acquired == 1 && receipt.discovered == 0 && receipt.closed == 1)
    #expect(await journal.entries == ["closed"])
}

@Test func cancellationAfterPrepareStillRetiresWithoutServing() async throws {
    let entered = Gate(), release = Gate(), journal = Journal(), plan = try singleServer()
    let worker = Task {
        await MountGeneration().run(plan: plan, acquire: { _ in
            OwnedServer(discover: { 1 }, close: { try Task.checkCancellation(); await journal.add("closed") })
        }, prepare: { _, _ in
            await entered.open(); await release.wait()
            return OwnedMount(serve: { Issue.record("must not serve") }, retire: {
                try Task.checkCancellation(); await journal.add("retired")
            }, finalize: { try Task.checkCancellation(); await journal.add("finalized") })
        })
    }
    await entered.wait(); worker.cancel(); await release.open()
    let receipt = await worker.value
    #expect(receipt.stop == .cancelled && receipt.prepared && !receipt.serveScheduled && receipt.retired && receipt.finalized && receipt.closed == 1)
    #expect(await journal.entries == ["retired", "closed", "finalized"])
}

@Test func activeCancellationUnblocksServeAndJoinsBeforeReturn() async throws {
    let started = Gate(), closed = Gate(), journal = Journal(), plan = try singleServer(), generation = MountGeneration()
    let worker = Task {
        await generation.run(plan: plan, acquire: { _ in
            OwnedServer(discover: { 1 }, close: {
                try Task.checkCancellation(); await journal.add("closed"); await closed.open()
            })
        }, prepare: { _, _ in
            OwnedMount(serve: {
                await started.open(); await closed.wait(); await journal.add("serve-joined")
            }, retire: { try Task.checkCancellation(); await journal.add("retired") },
                         finalize: { try Task.checkCancellation(); await journal.add("finalized") })
        })
    }
    await started.wait()
    let concurrent = await generation.run(plan: plan, acquire: { _ -> OwnedServer<Int> in
        Issue.record("must not reacquire"); throw Fault.secretCanary
    }, prepare: { _, _ in throw Fault.secretCanary })
    #expect(concurrent.stop == .alreadyUsed)
    worker.cancel()
    let receipt = await worker.value
    #expect(receipt.stop == .cancelled && receipt.retired && receipt.closed == 1 && receipt.cleanupFailures.isEmpty)
    #expect(await journal.entries == ["retired", "closed", "serve-joined", "finalized"])
    let later = await generation.run(plan: plan, acquire: { _ -> OwnedServer<Int> in
        Issue.record("must not replay"); throw Fault.secretCanary
    }, prepare: { _, _ in throw Fault.secretCanary })
    #expect(later.stop == .alreadyUsed)
}

@Test(arguments: [false, true]) func observedSessionTerminationRetiresWholeGeneration(monitorThrows: Bool) async throws {
    let started = Gate(), closed = Gate(), journal = Journal()
    let receipt = await MountGeneration().run(plan: try twoServers(), acquire: { server in
        let monitor: (@Sendable () async throws -> Void)?
        if server.name == "b" {
            monitor = {
                await started.wait()
                if monitorThrows { throw Fault.secretCanary }
            }
        } else { monitor = nil }
        return OwnedServer(discover: { server.name }, monitor: monitor, close: {
            await journal.add("close-" + server.name)
            if server.name == "a" { await closed.open() }
        })
    }, prepare: { _, _ in
        OwnedMount(serve: {
            await started.open(); await closed.wait(); await journal.add("serve-joined")
        }, retire: { await journal.add("retired") }, finalize: { await journal.add("finalized") })
    })
    #expect(receipt.stop == (monitorThrows ? .monitorFailed(1) : .sessionEnded(1)))
    #expect(!receipt.cleanCompletion && receipt.retired && receipt.closed == 2)
    #expect(await journal.entries == ["retired", "close-b", "close-a", "serve-joined", "finalized"])
}

@Test func normalServeCancelsAndJoinsMonitor() async throws {
    let monitoring = Gate(), journal = Journal()
    let receipt = await MountGeneration().run(plan: try singleServer(), acquire: { _ in
        OwnedServer(discover: { 1 }, monitor: {
            await monitoring.open()
            do { try await Task.sleep(for: .seconds(3600)) }
            catch { await journal.add("monitor-joined"); throw error }
        }, close: { await journal.add("closed") })
    }, prepare: { _, _ in
        OwnedMount(serve: { await monitoring.wait() }, retire: { await journal.add("retired") }, finalize: { await journal.add("finalized") })
    })
    #expect(receipt.cleanCompletion && receipt.closed == 1)
    let entries = await journal.entries
    #expect(entries.count == 4 && entries.contains("monitor-joined"))
    #expect(entries.filter { $0 != "monitor-joined" } == ["retired", "closed", "finalized"])
    #expect(entries.last == "finalized")
}

@Test(arguments: [false, true]) func additionalMonitorAndTransportJoinBeforeFinalize(transportFails: Bool) async throws {
    let primaryStarted = Gate(), subscriptionStarted = Gate(), serveStarted = Gate(), closed = Gate()
    let journal = Journal()
    let receipt = await MountGeneration().run(plan: try singleServer(), acquire: { _ in
        OwnedServer(discover: { 1 }, monitor: {
            await primaryStarted.open(); await subscriptionStarted.wait(); await serveStarted.wait()
            if transportFails { throw Fault.secretCanary }
            await closed.wait(); await journal.add("primary-joined")
        }, additionalMonitors: [{
            await subscriptionStarted.open(); await primaryStarted.wait(); await serveStarted.wait()
            if !transportFails { throw Fault.secretCanary }
            await closed.wait(); await journal.add("subscription-joined")
        }], close: { await journal.add("closed"); await closed.open() })
    }, prepare: { _, _ in
        OwnedMount(serve: { await serveStarted.open(); await closed.wait(); await journal.add("serve-joined") },
                   retire: { await journal.add("retired") }, finalize: { await journal.add("finalized") })
    })
    #expect(receipt.stop == .monitorFailed(0) && receipt.closed == 1 && receipt.retired && receipt.finalized)
    let entries = await journal.entries
    #expect(entries.prefix(2) == ["retired", "closed"])
    #expect(entries.contains(transportFails ? "subscription-joined" : "primary-joined"))
    #expect(entries.contains("serve-joined")); #expect(entries.last == "finalized")
}
