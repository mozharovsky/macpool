import ArgumentParser
import Foundation
@testable import MacpoolCLI
@testable import MacpoolPool
import Testing

/// Tests of the hosts that `macpool lease` tries when it cannot reach the host in `--pool`.
@Suite(.timeLimit(.minutes(1)))
struct LeaseFallbackTests {
    /// An error of a host that cannot be reached.
    private static let unreachable = CommandError.pool(.connection(path: "192.0.2.10:7373", reason: "refused"))

    /// Tries the hosts that this Mac paired with in their order, without the host in `--pool` and
    /// the hosts that a coordinator placed a lease on.
    @Test func triesTheDirectlyPairedHosts() throws {
        let parent = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = PoolDirectory(root: parent.appending(path: "pool", directoryHint: .isDirectory))
        let hub = try Self.key("a")
        var list = TrustList<TrustedHost>()
        list.insert(Self.host(hub, "hub"))
        try list.insert(Self.host(Self.key("b"), "west"))
        var placed = try Self.host(Self.key("c"), "placed")
        placed.introducedBy = hub
        list.insert(placed)
        try list.insert(Self.host(Self.key("d"), "east"))
        try list.save(to: directory)

        let fallback = try LeaseFallback(after: Self.unreachable, leaving: Self.selection("hub"), in: directory)
        #expect(fallback.remaining.map(\.name) == ["west", "east"])
        #expect(fallback.unreachable == Self.unreachable)
    }

    /// Starts after the reconnects of a waiting request with any error, and skips the host that
    /// queued the request.
    @Test func startsAfterTheReconnectsOfAWaitingRequest() throws {
        let parent = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = PoolDirectory(root: parent.appending(path: "pool", directoryHint: .isDirectory))
        var list = TrustList<TrustedHost>()
        try list.insert(Self.host(Self.key("a"), "hub"))
        try list.insert(Self.host(Self.key("b"), "west"))
        try list.save(to: directory)

        let closed = CommandError.pool(.connectionClosed)
        let fallback = try LeaseFallback(afterWaiting: closed, leaving: Self.selection("hub"), in: directory)
        #expect(fallback.remaining.map(\.name) == ["west"])
        #expect(fallback.unreachable == closed)
        #expect(throws: closed) {
            _ = try LeaseFallback(after: closed, leaving: Self.selection("hub"), in: directory)
        }
    }

    /// Rethrows an error when the host answered, and when the lease goes to the daemon on this Mac.
    @Test func rethrowsOtherFailures() throws {
        let parent = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = PoolDirectory(root: parent.appending(path: "pool", directoryHint: .isDirectory))
        var list = TrustList<TrustedHost>()
        try list.insert(Self.host(Self.key("a"), "hub"))
        try list.insert(Self.host(Self.key("b"), "west"))
        try list.save(to: directory)

        let refused = CommandError.pool(.greetingFailed(path: "192.0.2.10:7373", reason: "the host refused"))
        #expect(throws: refused) {
            _ = try LeaseFallback(after: refused, leaving: Self.selection("hub"), in: directory)
        }
        let local = CommandError.pool(.daemonUnreachable(path: "/tmp/daemon.sock", reason: "refused"))
        #expect(throws: local) {
            _ = try LeaseFallback(after: local, leaving: Self.selection(nil), in: directory)
        }
    }

    /// Fails with the error of the host in `--pool` when no other host can be reached.
    @Test func failsWhenNoHostAnswers() async throws {
        let hub = try await PairingDaemon(name: "hub")
        let client = try hub.clientDirectory()
        try await hub.pair(client)
        let west = try await PairingDaemon(name: "west")
        try await west.pair(client)
        await hub.stop()
        await west.stop()

        var selection = try Self.selection("hub")
        var fallback = try LeaseFallback(after: Self.unreachable, leaving: selection, in: client)
        #expect(fallback.remaining.map(\.name) == ["west"])
        do throws(CommandError) {
            _ = try await fallback.connectNext(selecting: &selection, in: client)
            Issue.record("a stopped host answered")
        } catch {
            #expect(error == Self.unreachable)
        }
        #expect(selection.host == "hub")
    }

    /// Sends the request to the next host after the coordinator cannot be reached and a host
    /// refuses the request.
    @Test func leasesFromTheNextHostThatTakesTheRequest() async throws {
        let hub = try await PairingDaemon(name: "hub")
        let client = try hub.clientDirectory()
        try await hub.pair(client)
        // The host offers no source, so it refuses the request.
        let west = try await PairingDaemon(name: "west")
        try await west.pair(client)
        // A host without a free slot reports to it, so it keeps the request in its queue.
        let east = try await PairingDaemon(name: "east")
        try await east.pair(client)
        let reporter = try east.clientDirectory()
        try await east.pair(reporter, inviting: "--may-host")
        let reports = try await Self.selection("east").connect(in: reporter)
        defer { reports.close() }
        try reports.send(PoolRequest.report(HostReport(
            address: "192.0.2.10",
            port: 7373,
            slots: 1,
            leases: 1,
            queued: 0,
            available: 0,
            sources: ["base"],
        )))
        #expect(await eventually { await east.daemon.summary().hosts.count == 1 })
        await hub.stop()

        let command = try #require(
            try Macpool.parseAsRoot([
                "lease", "--data-dir", client.root.path(percentEncoded: false), "--pool", "hub", "--from", "base",
            ]) as? LeaseCommand,
        )
        let run = Task { try await command.run() }
        #expect(await eventually { await east.daemon.summary().queue.map(\.source) == ["base"] })
        run.cancel()
        _ = await run.result
        await west.stop()
        await east.stop()
    }

    /// Creates a temporary directory.
    ///
    /// - Returns: The directory.
    /// - Throws: An error when the directory cannot be created.
    private static func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "mp-fallback-" + UUID().uuidString.prefix(8).lowercased(), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    /// Returns a fingerprint that repeats one character.
    ///
    /// - Parameter character: A hexadecimal digit.
    /// - Returns: The fingerprint.
    /// - Throws: An error when the text is no fingerprint.
    private static func key(_ character: Character) throws -> KeyFingerprint {
        try #require(KeyFingerprint(String(repeating: character, count: 64)))
    }

    /// Returns the record of a host that this Mac paired with.
    ///
    /// - Parameters:
    ///   - key: The host's key.
    ///   - name: The host's name.
    /// - Returns: The record.
    private static func host(_ key: KeyFingerprint, _ name: String) -> TrustedHost {
        TrustedHost(key: key, name: name, address: "127.0.0.1", port: 7373, pairedAt: Date())
    }

    /// Returns the host selection of `macpool lease`.
    ///
    /// - Parameter host: The value of `--pool`, or `nil` for the daemon on this Mac.
    /// - Returns: The selection.
    /// - Throws: An error when the arguments do not parse.
    private static func selection(_ host: String?) throws -> HostSelection {
        // A paired host takes the name of a source, and the daemon on this Mac takes a path.
        let options = host.map { ["--pool", $0, "--from", "base"] } ?? ["--from", "/tmp/base"]
        let command = try #require(try Macpool.parseAsRoot(["lease"] + options) as? LeaseCommand)
        return command.selection
    }
}
