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
        let mini = try await PairingDaemon(name: "mini")
        try await hub.pair(mini.directory, inviting: "--may-host")
        let reports = try await hub.connect(from: mini.directory)
        defer { reports.close() }
        var waiting = Self.report(available: 0)
        waiting.port = mini.port
        try reports.send(PoolRequest.report(waiting))
        #expect(await eventually { await hub.daemon.summary().hosts.count == 1 })

        let command = try #require(
            try Macpool.parseAsRoot([
                "lease", "--data-dir", client.root.path(percentEncoded: false), "--pool", "hub", "--from", "base",
            ]) as? LeaseCommand,
        )
        let run = Task { try await command.run() }
        #expect(await eventually { await hub.daemon.summary().queue.count == 1 })
        var list = try TrustList<TrustedHost>.load(from: client)
        let other = try #require(KeyFingerprint(String(repeating: "b", count: 64)))
        list.insert(TrustedHost(key: other, name: "hub", address: "127.0.0.1", port: 7373, pairedAt: Date()))
        try list.save(to: client)

        var free = Self.report(available: 1)
        free.port = mini.port
        try reports.send(PoolRequest.report(free))
        guard case let .grant(grant) = try await reports.receive(PoolReply.self) else {
            Issue.record("the coordinator sent no grant")
            run.cancel()
            await hub.stop()
            await mini.stop()
            return
        }
        try reports.send(PoolRequest.granted(ticket: grant.ticket))
        // The daemon at the host's port received no grant, so it refuses this Mac after it
        // presented its key. The command records the host and then fails.
        _ = await run.result
        let host = try PairingDaemon.key(of: mini.directory)
        let placed = try TrustedHost.paired(in: client).first { $0.key == host }
        #expect(try placed?.introducedBy == PairingDaemon.key(of: hub.directory))
        await hub.stop()
        await mini.stop()
    }

    /// Connects to the next address of a placed host when nothing listens at the first one and
    /// another Mac answers at the second one.
    @Test func triesTheNextAddressOfAPlacedHost() async throws {
        let hub = try await PairingDaemon(name: "hub")
        let client = try hub.clientDirectory()
        try await hub.pair(client)
        let stranger = try await PairingDaemon(name: "stranger")
        let mini = try await PairingDaemon(name: "mini")
        // The test reports for the daemon that listens at the second address, with its key.
        try await hub.pair(mini.directory, inviting: "--may-host")
        let reports = try await hub.connect(from: mini.directory)
        defer { reports.close() }
        var report = Self.report(available: 1)
        report.otherAddresses = [
            HostAddress(address: "127.0.0.1", port: stranger.port),
            HostAddress(address: "127.0.0.1", port: mini.port),
        ]
        try reports.send(PoolRequest.report(report))
        #expect(await eventually { await hub.daemon.summary().hosts.count == 1 })

        let command = try #require(
            try Macpool.parseAsRoot([
                "lease", "--data-dir", client.root.path(percentEncoded: false), "--pool", "hub", "--from", "base",
            ]) as? LeaseCommand,
        )
        let run = Task { try await command.run() }
        guard case let .grant(grant) = try await reports.receive(PoolReply.self) else {
            Issue.record("the coordinator sent no grant")
            run.cancel()
            await hub.stop()
            await stranger.stop()
            await mini.stop()
            return
        }
        try reports.send(PoolRequest.granted(ticket: grant.ticket))
        // The daemon at the last address received no grant, so it refuses this Mac after the
        // handshake. A refusal there shows that the command got past the other addresses.
        let result = await run.result
        guard case let .failure(error) = result, case let .pool(.greetingFailed(path, _))? = error as? CommandError
        else {
            Issue.record("the command did not reach the last address: \(result)")
            await hub.stop()
            await stranger.stop()
            await mini.stop()
            return
        }
        #expect(path.hasSuffix(":\(mini.port)"))
        let key = try PairingDaemon.key(of: mini.directory)
        #expect(try TrustedHost.paired(in: client).first { $0.key == key }?.port == mini.port)
        await hub.stop()
        await stranger.stop()
        await mini.stop()
    }

    /// Keeps the recorded address of a placed host when nothing listens there and another Mac
    /// answers at the host's other address.
    @Test func keepsTheRecordedAddressWhenNoAddressAnswers() async throws {
        let hub = try await PairingDaemon(name: "hub")
        let client = try hub.clientDirectory()
        try await hub.pair(client)
        let stranger = try await PairingDaemon(name: "stranger")
        let mini = try hub.clientDirectory()
        try await hub.pair(mini, inviting: "--may-host")
        let reports = try await hub.connect(from: mini)
        defer { reports.close() }
        let key = try PairingDaemon.key(of: mini)
        // An earlier placement recorded the host at the first address, where nothing listens now.
        let earlier = PlacedHost(name: "mini", key: key, address: "127.0.0.1", port: 1)
        try TrustedHost.introduce(earlier, by: PairingDaemon.key(of: hub.directory), in: client)
        var report = Self.report(available: 1)
        report.otherAddresses = [HostAddress(address: "127.0.0.1", port: stranger.port)]
        try reports.send(PoolRequest.report(report))
        #expect(await eventually { await hub.daemon.summary().hosts.count == 1 })

        let command = try #require(
            try Macpool.parseAsRoot([
                "lease", "--data-dir", client.root.path(percentEncoded: false), "--pool", "hub", "--from", "base",
            ]) as? LeaseCommand,
        )
        let run = Task { try await command.run() }
        guard case let .grant(grant) = try await reports.receive(PoolReply.self) else {
            Issue.record("the coordinator sent no grant")
            run.cancel()
            await hub.stop()
            await stranger.stop()
            return
        }
        try reports.send(PoolRequest.granted(ticket: grant.ticket))
        let result = await run.result
        guard case let .failure(error) = result, case .pool(.hostKeyMismatch)? = error as? CommandError else {
            Issue.record("the command did not fail with the other Mac's key: \(result)")
            await hub.stop()
            await stranger.stop()
            return
        }
        #expect(try TrustedHost.paired(in: client).first { $0.key == key }?.port == 1)
        await hub.stop()
        await stranger.stop()
    }

    /// Ends at once when the command ends while it connects to a placed host that doesn't answer.
    /// Control-C reaches the command the same way, as an event during the attempt.
    @Test func endsWhileConnectingToAPlacedHost() async throws {
        let hub = try await PairingDaemon(name: "hub")
        let client = try hub.clientDirectory()
        try await hub.pair(client)
        let silent = try await SilentListener()
        defer { silent.stop() }
        let reporter = try hub.clientDirectory()
        try await hub.pair(reporter, inviting: "--may-host")
        let reports = try await hub.connect(from: reporter)
        defer { reports.close() }
        var report = Self.report(available: 1)
        report.otherAddresses = [HostAddress(address: "127.0.0.1", port: silent.port)]
        try reports.send(PoolRequest.report(report))
        #expect(await eventually { await hub.daemon.summary().hosts.count == 1 })

        let command = try #require(
            try Macpool.parseAsRoot([
                "lease", "--data-dir", client.root.path(percentEncoded: false), "--pool", "hub", "--from", "base",
            ]) as? LeaseCommand,
        )
        let run = Task { try await command.run() }
        guard case let .grant(grant) = try await reports.receive(PoolReply.self) else {
            Issue.record("the coordinator sent no grant")
            run.cancel()
            await hub.stop()
            return
        }
        try reports.send(PoolRequest.granted(ticket: grant.ticket))
        // Once the listener accepts, the command waits 10 seconds for the handshake.
        let connection = try #require(await silent.nextConnection(within: .seconds(10)))
        defer { connection.close() }
        let cancelled = ContinuousClock.now
        run.cancel()
        let result = await run.result
        #expect(ContinuousClock.now - cancelled < .seconds(3))
        guard case let .failure(error) = result, case .interrupted? = error as? CommandError else {
            Issue.record("the command did not end as interrupted: \(result)")
            await hub.stop()
            return
        }
        await hub.stop()
    }

    /// Tries the address that this Mac recorded for a placed host first, and the others in the
    /// order of the host's report.
    @Test func ordersTheAddressesOfAPlacedHost() throws {
        let key = try #require(KeyFingerprint(String(repeating: "c", count: 64)))
        let placed = PlacedHost(name: "mini", key: key, address: "192.0.2.10", port: 7373, otherAddresses: [
            HostAddress(address: "192.168.64.1", port: 7373),
            HostAddress(address: "2001:db8::10", port: 7373),
        ])
        let order = { (recorded: TrustedHost?) in
            LeaseCommand.candidates(of: placed, recorded: recorded).map(\.address)
        }
        #expect(order(nil) == ["192.0.2.10", "192.168.64.1", "2001:db8::10"])
        var record = TrustedHost(key: key, name: "mini", address: "2001:db8::10", port: 7373, pairedAt: Date())
        #expect(order(record) == ["2001:db8::10", "192.0.2.10", "192.168.64.1"])
        record.address = "2001:0db8:0:0:0:0:0:10"
        #expect(order(record) == ["2001:db8::10", "192.0.2.10", "192.168.64.1"])
        record.port = 7480
        #expect(order(record) == ["192.0.2.10", "192.168.64.1", "2001:db8::10"])
        let isSingle = LeaseCommand.candidates(of: placed, recorded: nil).allSatisfy(\.otherAddresses.isEmpty)
        #expect(isSingle)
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
}
