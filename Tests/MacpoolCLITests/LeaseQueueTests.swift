import ArgumentParser
import Foundation
@testable import MacpoolCLI
@testable import MacpoolPool
import Synchronization
import Testing

/// Tests of `macpool lease` while its request waits in a coordinator's queue.
@Suite(.timeLimit(.minutes(1)))
struct LeaseQueueTests {
    /// Sends the waiting request again after the coordinator closed the connection, and the
    /// coordinator places the request that it kept.
    @Test func sendsAWaitingRequestAgain() async throws {
        let clock = AwakeClock()
        let hub = try await PairingDaemon(name: "hub", awakeTime: { clock.now })
        let client = try hub.clientDirectory()
        try await hub.pair(client)
        let reporter = try hub.clientDirectory()
        try await hub.pair(reporter, inviting: "--may-host")
        let silent = try await hub.connect(from: reporter)
        try silent.send(PoolRequest.report(Self.report(available: 0)))
        #expect(await eventually { await hub.daemon.summary().hosts.count == 1 })

        let command = try #require(
            try Macpool.parseAsRoot([
                "lease", "--data-dir", client.root.path(percentEncoded: false), "--pool", "hub", "--from", "base",
            ]) as? LeaseCommand,
        )
        let run = Task { try await command.run() }
        #expect(await eventually { await hub.daemon.summary().queue.count == 1 })

        // Both connections fall silent on the daemon's clock, so the daemon closes them.
        clock.advance(by: PoolDaemon.peerSilenceLimit)
        await hub.daemon.tick()
        silent.close()
        let reports = try await hub.connect(from: reporter)
        try reports.send(PoolRequest.report(Self.report(available: 1)))
        // The coordinator sends a grant only for a request whose Mac is connected.
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(10))
            reports.close()
        }
        let reply = try await reports.receive(PoolReply.self)
        watchdog.cancel()
        guard case let .grant(grant) = reply else {
            Issue.record("the coordinator sent no grant: \(String(describing: reply))")
            run.cancel()
            await hub.stop()
            return
        }
        #expect(try grant.client == PairingDaemon.key(of: client))
        #expect(await hub.daemon.summary().queue.count == 1)
        run.cancel()
        _ = await run.result
        reports.close()
        await hub.stop()
    }

    /// Sends the waiting request to a host that this Mac paired with once the coordinator stays
    /// away for the whole reconnect time.
    @Test func fallsBackAfterTheReconnectTime() async throws {
        let hub = try await PairingDaemon(name: "hub")
        let client = try hub.clientDirectory()
        try await hub.pair(client)
        let hubReporter = try hub.clientDirectory()
        try await hub.pair(hubReporter, inviting: "--may-host")
        let hubReports = try await hub.connect(from: hubReporter)
        defer { hubReports.close() }
        try hubReports.send(PoolRequest.report(Self.report(available: 0)))
        #expect(await eventually { await hub.daemon.summary().hosts.count == 1 })
        // A host without a free slot reports to the second daemon, so it queues the request too.
        let east = try await PairingDaemon(name: "east")
        try await east.pair(client)
        let eastReporter = try east.clientDirectory()
        try await east.pair(eastReporter, inviting: "--may-host")
        let eastReports = try await east.connect(from: eastReporter)
        defer { eastReports.close() }
        try eastReports.send(PoolRequest.report(Self.report(available: 0)))
        #expect(await eventually { await east.daemon.summary().hosts.count == 1 })

        let command = try #require(
            try Macpool.parseAsRoot([
                "lease", "--data-dir", client.root.path(percentEncoded: false), "--pool", "hub", "--from", "base",
                "--queue-reconnect-seconds", "2",
            ]) as? LeaseCommand,
        )
        let run = Task { try await command.run() }
        #expect(await eventually { await hub.daemon.summary().queue.count == 1 })
        await hub.stop()

        #expect(await eventually { await east.daemon.summary().queue.map(\.source) == ["base"] })
        run.cancel()
        _ = await run.result
        await east.stop()
    }

    /// Continues a fallback with the hosts that it has not tried when the host that it reached
    /// stays away too. The coordinator that the command left gets no second turn.
    @Test func continuesTheFallbackOfAWaitingRequest() async throws {
        let hub = try await PairingDaemon(name: "hub")
        let client = try hub.clientDirectory()
        try await hub.pair(client)
        let hubReporter = try hub.clientDirectory()
        try await hub.pair(hubReporter, inviting: "--may-host")
        var hubReports = try await hub.connect(from: hubReporter)
        try hubReports.send(PoolRequest.report(Self.report(available: 0)))
        #expect(await eventually { await hub.daemon.summary().hosts.count == 1 })
        var queues: [PairingDaemon] = []
        var reports: [MessageChannel] = []
        for name in ["east", "west"] {
            let daemon = try await PairingDaemon(name: name)
            try await daemon.pair(client)
            let reporter = try daemon.clientDirectory()
            try await daemon.pair(reporter, inviting: "--may-host")
            let channel = try await daemon.connect(from: reporter)
            try channel.send(PoolRequest.report(Self.report(available: 0)))
            #expect(await eventually { await daemon.daemon.summary().hosts.count == 1 })
            queues.append(daemon)
            reports.append(channel)
        }
        let east = queues[0]
        let west = queues[1]

        let command = try #require(
            try Macpool.parseAsRoot([
                "lease", "--data-dir", client.root.path(percentEncoded: false), "--pool", "hub", "--from", "base",
                "--queue-reconnect-seconds", "2",
            ]) as? LeaseCommand,
        )
        let run = Task { try await command.run() }
        #expect(await eventually { await hub.daemon.summary().queue.count == 1 })
        hubReports.close()
        await hub.stop()
        #expect(await eventually { await east.daemon.summary().queue.count == 1 })
        // The coordinator answers again and would queue the request, so only the kept fallback
        // sends the request past it.
        try await hub.restart()
        hubReports = try await hub.connect(from: hubReporter)
        try hubReports.send(PoolRequest.report(Self.report(available: 0)))
        #expect(await eventually { await hub.daemon.summary().hosts.count == 1 })
        reports[0].close()
        await east.stop()

        #expect(await eventually { await west.daemon.summary().queue.count == 1 })
        run.cancel()
        _ = await run.result
        hubReports.close()
        reports[1].close()
        await hub.stop()
        await west.stop()
    }

    /// Returns a report of a host with one slot and the source `base`.
    ///
    /// - Parameter available: The free slots.
    /// - Returns: The report.
    private static func report(available: Int) -> HostReport {
        HostReport(
            address: "192.0.2.10",
            port: 7373,
            slots: 1,
            leases: 1 - available,
            queued: 0,
            available: available,
            sources: ["base"],
        )
    }
}

/// A clock that stops while this Mac sleeps and that a test moves forward.
private final class AwakeClock: Sendable {
    /// The time that the test added.
    private let offset = Mutex(Duration.zero)

    /// The current time with the added time.
    var now: SuspendingClock.Instant {
        SuspendingClock().now + offset.withLock { $0 }
    }

    /// Moves the clock forward.
    ///
    /// - Parameter duration: The time to add.
    func advance(by duration: Duration) {
        offset.withLock { $0 += duration }
    }
}
