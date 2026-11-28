import ArgumentParser
import Foundation
@testable import MacpoolCLI
@testable import MacpoolPool
import Testing

/// Tests of the removal of placed host records that no longer serve this Mac.
@Suite(.timeLimit(.minutes(1)))
struct IdleHostSweepTests {
    /// A time long enough ago that every placed record counts as old.
    private static let long = Date(timeIntervalSince1970: 1_700_000_000)

    /// Checks only the placed hosts whose latest placement is old enough.
    @Test func checksOnlyOldPlacedHosts() throws {
        let parent = FileManager.default.temporaryDirectory
            .appending(path: "mp-sweep-" + UUID().uuidString.prefix(8).lowercased(), directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = PoolDirectory(root: parent.appending(path: "pool", directoryHint: .isDirectory))
        let coordinator = try Self.key("a")
        let now = Date()
        var list = TrustList<TrustedHost>()
        try list.insert(Self.record(Self.key("b"), "paired", pairedAt: Self.long))
        try list.insert(Self.record(Self.key("c"), "old", pairedAt: Self.long, placedBy: coordinator))
        let young = now.addingTimeInterval(-IdleHostSweep.minimumAge + 1)
        try list.insert(Self.record(Self.key("d"), "young", pairedAt: young, placedBy: coordinator))
        try list.save(to: directory)

        #expect(try IdleHostSweep.candidates(in: directory, now: now).map(\.name) == ["old"])
    }

    /// Removes the placed hosts that refuse this Mac or hold nothing of it, and keeps hosts that
    /// cannot be reached or hold a request of this Mac.
    @Test func removesHostsThatHoldNothing() async throws {
        let known = try await PairingDaemon(name: "known")
        let client = try known.clientDirectory()
        try await known.pair(client)
        let waiting = try await PairingDaemon(name: "waiting")
        let reports = try await Self.coordinate(on: waiting, pairing: client)
        defer { reports.close() }
        let request = try await waiting.connect(from: client)
        defer { request.close() }
        try request.send(PoolRequest.lease(LeaseTerms(source: "base", timeToLive: 60, requestID: UUID())))
        #expect(try await request.receive(PoolReply.self) == .queued(position: 1))
        let stranger = try await PairingDaemon(name: "stranger")
        let gone = try await PairingDaemon(name: "gone")
        await gone.stop()
        try Self.recordPlacements(on: [known, waiting, stranger, gone], in: client)

        let idle = await IdleHostSweep.idleHosts(in: client)
        #expect(Set(idle.map(\.name)) == ["known", "stranger"])
        IdleHostSweep.forget(idle, in: client)
        #expect(try TrustedHost.paired(in: client).map(\.name) == ["waiting", "gone"])
        await known.stop()
        await waiting.stop()
        await stranger.stop()
    }

    /// Removes an idle placed host while a lease waits in the coordinator's queue.
    @Test func removesIdleHostsWhileALeaseWaits() async throws {
        let hub = try await PairingDaemon(name: "hub")
        let client = try hub.clientDirectory()
        let reports = try await Self.coordinate(on: hub, pairing: client)
        defer { reports.close() }
        let stranger = try await PairingDaemon(name: "stranger")
        try Self.recordPlacements(on: [stranger], in: client)

        let command = try #require(
            try Macpool.parseAsRoot([
                "lease", "--data-dir", client.root.path(percentEncoded: false), "--pool", "hub", "--from", "base",
            ]) as? LeaseCommand,
        )
        let run = Task { try await command.run() }
        #expect(await eventually { (try? TrustedHost.paired(in: client).map(\.name)) == ["hub"] })
        #expect(await hub.daemon.summary().queue.count == 1)
        run.cancel()
        _ = await run.result
        await hub.stop()
        await stranger.stop()
    }

    /// Lets a host without a free slot report to a daemon, so requests for `base` wait in the
    /// daemon's queue, and pairs a client with the daemon.
    ///
    /// - Parameters:
    ///   - coordinator: The daemon.
    ///   - client: The client's data directory.
    /// - Returns: The host's connection. The host stays in the daemon's table while it is open.
    /// - Throws: An error when a pairing fails or the report does not arrive.
    private static func coordinate(on coordinator: PairingDaemon, pairing client: PoolDirectory) async throws
        -> MessageChannel {
        try await coordinator.pair(client)
        let reporter = try coordinator.clientDirectory()
        try await coordinator.pair(reporter, inviting: "--may-host")
        let reports = try await coordinator.connect(from: reporter)
        try reports.send(PoolRequest.report(HostReport(
            address: "192.0.2.10",
            port: 7373,
            slots: 1,
            leases: 1,
            queued: 0,
            available: 0,
            sources: ["base"],
        )))
        guard await eventually({ await coordinator.daemon.summary().hosts.count == 1 }) else {
            reports.close()
            throw PoolError.connectionClosed
        }
        return reports
    }

    /// Records the daemons as hosts that a coordinator placed a lease on long ago.
    ///
    /// - Parameters:
    ///   - daemons: The daemons. A client record of a daemon keeps its address and port.
    ///   - client: The client's data directory.
    /// - Throws: An error when a key or the list cannot be read or written.
    private static func recordPlacements(on daemons: [PairingDaemon], in client: PoolDirectory) throws {
        var list = try TrustList<TrustedHost>.load(from: client)
        let coordinator = try Self.key("e")
        for daemon in daemons {
            let key = try PairingDaemon.key(of: daemon.directory)
            var record = list[key] ?? Self.record(key, daemon.name, pairedAt: Self.long)
            record.port = list[key]?.port ?? daemon.port
            record.pairedAt = Self.long
            record.introducedBy = coordinator
            list.insert(record)
        }
        try list.save(to: client)
    }

    /// Returns a fingerprint that repeats one character.
    ///
    /// - Parameter character: A hexadecimal digit.
    /// - Returns: The fingerprint.
    /// - Throws: An error when the text is no fingerprint.
    private static func key(_ character: Character) throws -> KeyFingerprint {
        try #require(KeyFingerprint(String(repeating: character, count: 64)))
    }

    /// Returns the record of a host on the loopback interface.
    ///
    /// - Parameters:
    ///   - key: The host's key.
    ///   - name: The host's name.
    ///   - pairedAt: The time of the pairing or the latest placement.
    ///   - coordinator: The coordinator that placed a lease on the host, or `nil` for a pairing.
    /// - Returns: The record.
    private static func record(
        _ key: KeyFingerprint,
        _ name: String,
        pairedAt: Date,
        placedBy coordinator: KeyFingerprint? = nil,
    ) -> TrustedHost {
        var record = TrustedHost(key: key, name: name, address: "127.0.0.1", port: 7373, pairedAt: pairedAt)
        record.introducedBy = coordinator
        return record
    }
}
