import ArgumentParser
import Foundation
@testable import MacpoolCLI
@testable import MacpoolPool
import Testing

/// Tests of `macpool lease` when a coordinator places its request on a host.
@Suite(.timeLimit(.minutes(1)))
struct LeasePlacementTests {
    /// Records the placed host under the coordinator that the command connected to, though
    /// another host took the coordinator's name while the request waited.
    @Test func recordsTheCoordinatorOfTheConnection() async throws {
        let hub = try await PairingDaemon(name: "hub")
        let client = try hub.clientDirectory()
        try await hub.pair(client)
        let reporter = try hub.clientDirectory()
        try await hub.pair(reporter, inviting: "--may-host")
        let reports = try await PoolClient.connect(to: TrustedHost.named("hub", in: reporter), directory: reporter)
        defer { reports.close() }
        try reports.send(PoolRequest.report(Self.report(available: 0)))
        #expect(await Self.eventually { await hub.daemon.summary().hosts.count == 1 })

        let command = try #require(
            try Macpool.parseAsRoot([
                "lease", "--data-dir", client.root.path(percentEncoded: false), "--pool", "hub", "--from", "base",
            ]) as? LeaseCommand,
        )
        let run = Task { try await command.run() }
        #expect(await Self.eventually { await hub.daemon.summary().queue.count == 1 })
        var list = try TrustList<TrustedHost>.load(from: client)
        let other = try #require(KeyFingerprint(String(repeating: "b", count: 64)))
        list.insert(TrustedHost(key: other, name: "hub", address: "127.0.0.1", port: 7373, pairedAt: Date()))
        try list.save(to: client)

        try reports.send(PoolRequest.report(Self.report(available: 1)))
        guard case let .grant(grant) = try await reports.receive(PoolReply.self) else {
            Issue.record("the coordinator sent no grant")
            run.cancel()
            await hub.stop()
            return
        }
        try reports.send(PoolRequest.granted(ticket: grant.ticket))
        // Nothing listens on the host's port, so the command fails once it turns to the host.
        _ = await run.result
        let host = try PairingDaemon.key(of: reporter)
        let placed = try TrustedHost.paired(in: client).first { $0.key == host }
        #expect(try placed?.introducedBy == PairingDaemon.key(of: hub.directory))
        await hub.stop()
    }

    /// Returns a report of a host with one slot and the source `base` on a port where nothing
    /// listens.
    ///
    /// - Parameter available: The free slots.
    /// - Returns: The report.
    private static func report(available: Int) -> HostReport {
        HostReport(
            address: "127.0.0.1",
            port: 1,
            slots: 1,
            leases: 1 - available,
            queued: 0,
            available: available,
            sources: ["base"],
        )
    }

    /// Waits up to 10 seconds for a condition.
    ///
    /// - Parameter condition: The condition.
    /// - Returns: Whether the condition held before the deadline.
    private static func eventually(_ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}
