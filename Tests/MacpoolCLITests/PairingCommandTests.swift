import ArgumentParser
import Foundation
import Logging
@testable import MacpoolCLI
@testable import MacpoolPool
import Synchronization
import Testing

/// Tests of the commands that pair Macs and end their pairings.
struct PairingCommandTests {
    /// Prints a code with the listener's address and then the Mac that pairs with it.
    @Test func invitesAMac() async throws {
        let host = try await PairingDaemon()
        let invitation = try await host.invite("--priority-ceiling", "3")
        #expect(invitation.code.address == "127.0.0.1")
        #expect(invitation.code.port == host.port)
        #expect(invitation.output.all.count == 2)
        #expect(invitation.output.all.last?.hasPrefix("expires_at=") == true)

        let client = try host.clientDirectory()
        let paired = try await PoolClient.pair(using: invitation.code, name: "runner", directory: client)
        #expect(paired.name == "lab")
        let key = try PairingDaemon.key(of: client)
        #expect(try await invitation.finish() == ["paired \(PeerText.name("runner", key: key))"])
        let clients = try TrustedClient.paired(in: host.directory)
        #expect(clients.map(\.key) == [key])
        #expect(clients.first?.priorityCeiling == 3)
        #expect(clients.first?.mayHost == false)
        await host.stop()
    }

    /// Lets the Mac that pairs report as a host with `--may-host`.
    @Test func invitesAHost() async throws {
        let host = try await PairingDaemon()
        let invitation = try await host.invite("--may-host")
        let client = try host.clientDirectory()
        _ = try await PoolClient.pair(using: invitation.code, name: "mini", directory: client)
        let key = try PairingDaemon.key(of: client)
        #expect(try await invitation.finish() == ["paired \(PeerText.name("mini", key: key))"])
        #expect(try TrustedClient.paired(in: host.directory).map(\.mayHost) == [true])
        await host.stop()
    }

    /// Gives the other Mac the address of `--address` instead of the listener's address.
    @Test func invitesWithAnotherAddress() async throws {
        let host = try await PairingDaemon()
        let invitation = try await host.invite("--address", "lab.example")
        #expect(invitation.code.address == "lab.example")
        invitation.task.cancel()
        await host.stop()
    }

    /// Warns about a wrong code and keeps the invitation open for the right one.
    @Test func warnsAboutAWrongCode() async throws {
        let host = try await PairingDaemon()
        let invitation = try await host.invite()
        let code = invitation.code
        let wrong = try PairingCode(
            address: code.address,
            port: code.port,
            hostKey: PairingDaemon.key(of: host.directory),
            secret: [UInt8](repeating: 0, count: PairingCode.secretBytes),
        )
        let client = try host.clientDirectory()
        await #expect(throws: PoolError.self) {
            try await PoolClient.pair(using: wrong, name: "runner", directory: client)
        }
        _ = try await PoolClient.pair(using: code, name: "runner", directory: client)
        let lines = try await invitation.finish()
        #expect(invitation.warnings.all == ["A Mac sent a wrong code. The invitation stays open."])
        #expect(lines.first?.hasPrefix("paired ") == true)
        await host.stop()
    }

    /// Reports a Mac that had paired before.
    @Test func reportsAMacThatPairedBefore() async throws {
        let host = try await PairingDaemon()
        let client = try host.clientDirectory()
        let first = try await host.invite()
        _ = try await PoolClient.pair(using: first.code, name: "runner", directory: client)
        _ = try await first.finish()

        let second = try await host.invite()
        _ = try await PoolClient.pair(using: second.code, name: "renamed", directory: client)
        let key = try PairingDaemon.key(of: client)
        #expect(try await second.finish() == ["already paired \(PeerText.name("runner", key: key))"])
        await host.stop()
    }

    /// Fails with the daemon's reason when the daemon does not listen for paired Macs.
    @Test func failsWithoutAListener() async throws {
        let host = try await PairingDaemon(listening: false)
        let command = try #require(
            try Macpool.parseAsRoot(["host", "invite", "--data-dir", host.path]) as? HostInviteCommand,
        )
        await #expect(throws: CommandError.pool(.daemonRefused(message: "the host does not listen for paired Macs"))) {
            try await command.perform(printing: { _ in }, warning: { _ in })
        }
        await host.stop()
    }

    /// Rejects a negative priority ceiling before it asks the daemon.
    @Test func refusesANegativeCeiling() {
        #expect(throws: (any Error).self) {
            try Macpool.parseAsRoot(["host", "invite", "--priority-ceiling", "-1"])
        }
    }

    /// Revokes a Mac by its short key in any case and prints what ended.
    @Test func revokesAMac() async throws {
        let host = try await PairingDaemon()
        let client = try await host.pairedClient()
        let key = try PairingDaemon.key(of: client)

        let revoke = try #require(
            try Macpool.parseAsRoot(["host", "revoke", "--data-dir", host.path, key.shortKey.uppercased()])
                as? HostRevokeCommand,
        )
        #expect(try await revoke.lines() == ["revoked \(PeerText.name("runner", key: key)) connections=0 leases=0"])
        #expect(try TrustedClient.paired(in: host.directory).first?.isBlocked == true)

        let unknown = try #require(
            try Macpool.parseAsRoot(["host", "revoke", "--data-dir", host.path, "aaaa-aaaa-aaaa-aaaa"])
                as? HostRevokeCommand,
        )
        let error = await #expect(throws: CommandError.self) {
            try await unknown.lines()
        }
        #expect(error?.description.contains("no paired Mac has the key aaaa-aaaa-aaaa-aaaa") == true)
        await host.stop()
    }

    /// Unblocks a revoked Mac by its short key in any case and prints the Mac.
    @Test func unblocksAMac() async throws {
        let host = try await PairingDaemon()
        let client = try await host.pairedClient()
        let key = try PairingDaemon.key(of: client)
        let revoke = try #require(
            try Macpool.parseAsRoot(["host", "revoke", "--data-dir", host.path, key.shortKey]) as? HostRevokeCommand,
        )
        _ = try await revoke.lines()

        let unblock = try #require(
            try Macpool.parseAsRoot(["host", "unblock", "--data-dir", host.path, key.shortKey.uppercased()])
                as? HostUnblockCommand,
        )
        #expect(try await unblock.lines() == ["unblocked \(PeerText.name("runner", key: key))"])
        #expect(try TrustedClient.paired(in: host.directory).first?.isBlocked == false)
        await host.stop()
    }

    /// Pairs with the code and prints the host and this Mac's key, which the host prints too.
    @Test func addsAHost() async throws {
        let host = try await PairingDaemon()
        let invitation = try await host.invite()
        let client = try host.clientDirectory()
        let add = try #require(
            try Macpool.parseAsRoot([
                "pool", "add", "--data-dir", client.root.path(percentEncoded: false), "--name", "runner",
                invitation.code.description,
            ]) as? PoolAddCommand,
        )
        let hostKey = try PairingDaemon.key(of: host.directory)
        let clientKey = try PairingDaemon.key(of: client)
        #expect(try await add.lines(pairingWith: #require(add.code)) == [
            "paired \(PeerText.name("lab", key: hostKey))",
            "this_mac=\(clientKey.shortKey)",
        ])
        #expect(try await invitation.finish() == ["paired \(PeerText.name("runner", key: clientKey))"])
        let hosts = try TrustedHost.paired(in: client)
        #expect(hosts.map(\.key) == [hostKey])
        #expect(hosts.first?.address == "127.0.0.1")
        await host.stop()
    }

    /// Gives the host this Mac's name when `--name` is missing.
    @Test func addsWithThisMacsName() async throws {
        let host = try await PairingDaemon()
        let invitation = try await host.invite()
        let client = try host.clientDirectory()
        let add = try #require(
            try Macpool.parseAsRoot(["pool", "add", "--data-dir", client.root.path(percentEncoded: false)])
                as? PoolAddCommand,
        )
        _ = try await add.lines(pairingWith: " \(invitation.code)\n")
        _ = try await invitation.finish()
        #expect(try TrustedClient.paired(in: host.directory).map(\.name) == [PairedMac.localName()])
        await host.stop()
    }

    /// Refuses text that is not a code and a name that a host would refuse.
    @Test func refusesInvalidAdditions() async throws {
        let add = try #require(try Macpool.parseAsRoot(["pool", "add"]) as? PoolAddCommand)
        await #expect(throws: CommandError.self) {
            try await add.lines(pairingWith: "macpool1:192.0.2.20:7373")
        }
        #expect(throws: (any Error).self) {
            try Macpool.parseAsRoot(["pool", "add", "--name", "\u{202E}runner"])
        }
    }

    /// Asks the host to forget this Mac and removes the host from the list.
    @Test func removesAHost() async throws {
        let host = try await PairingDaemon()
        let client = try await host.pairedClient()
        let hostKey = try PairingDaemon.key(of: host.directory)
        let remove = try #require(
            try Macpool.parseAsRoot(["pool", "remove", "--data-dir", client.root.path(percentEncoded: false), "lab"])
                as? PoolRemoveCommand,
        )
        #expect(try await remove.lines() == ["removed \(PeerText.name("lab", key: hostKey)) leases=0"])
        #expect(try TrustedHost.paired(in: client).isEmpty)
        #expect(try TrustedClient.paired(in: host.directory).isEmpty)
        await host.stop()
    }

    /// Keeps a host that refuses this Mac, and removes it with `--local`.
    @Test func removesARevokingHostLocally() async throws {
        let host = try await PairingDaemon()
        let client = try await host.pairedClient()
        let clientKey = try PairingDaemon.key(of: client)
        _ = try await PoolClient.send(.revoke(key: clientKey.shortKey), to: host.directory)
        let path = client.root.path(percentEncoded: false)

        let remove = try #require(
            try Macpool.parseAsRoot(["pool", "remove", "--data-dir", path, "lab"]) as? PoolRemoveCommand,
        )
        let error = await #expect(throws: CommandError.self) {
            try await remove.lines()
        }
        #expect(error?.description.contains("--local") == true)
        #expect(try TrustedHost.paired(in: client).count == 1)

        let local = try #require(
            try Macpool.parseAsRoot(["pool", "remove", "--data-dir", path, "--local", "lab"]) as? PoolRemoveCommand,
        )
        let hostKey = try PairingDaemon.key(of: host.directory)
        #expect(try await local.lines() == ["removed \(PeerText.name("lab", key: hostKey))"])
        #expect(try TrustedHost.paired(in: client).isEmpty)
        #expect(try TrustedClient.paired(in: host.directory).first?.isBlocked == true)
        await host.stop()
    }

    /// Refuses `--end-leases` with `--local`, because only the host can end leases.
    @Test func refusesEndingLeasesLocally() {
        #expect(throws: (any Error).self) {
            try Macpool.parseAsRoot(["pool", "remove", "--local", "--end-leases", "lab"])
        }
    }
}

/// A daemon in the test process that listens for paired Macs on 127.0.0.1.
///
/// The daemon launches no supervisors, because the tests lease nothing.
final class PairingDaemon {
    /// The temporary directory that holds the data directories.
    private let parent: URL

    /// The daemon's data directory.
    let directory: PoolDirectory

    /// The name that the daemon gives Macs that pair with it.
    let name: String

    /// The daemon. ``restart()`` replaces it.
    private(set) var daemon: PoolDaemon

    /// The daemon's clock that stops while this Mac sleeps.
    private let awakeTime: @Sendable () -> SuspendingClock.Instant

    /// The port of the listener, or 0 without one.
    let port: UInt16

    /// The number of client directories that ``clientDirectory()`` created.
    private var clients = 0

    /// Starts the daemon and waits until it listens.
    ///
    /// - Parameters:
    ///   - name: The name that the daemon gives Macs that pair with it.
    ///   - listening: Whether the daemon listens for paired Macs.
    ///   - awakeTime: The daemon's clock that stops while this Mac sleeps.
    /// - Throws: An error when the daemon does not start or does not listen within 10 seconds.
    init(
        name: String = "lab",
        listening: Bool = true,
        awakeTime: @escaping @Sendable () -> SuspendingClock.Instant = { SuspendingClock().now },
    ) async throws {
        self.name = name
        self.awakeTime = awakeTime
        parent = FileManager.default.temporaryDirectory
            .appending(path: "mp-" + UUID().uuidString.prefix(8).lowercased(), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        directory = PoolDirectory(root: parent.appending(path: "pool", directoryHint: .isDirectory))
        daemon = try Self.daemon(named: name, in: directory, listeningOn: listening ? 0 : nil, awakeTime: awakeTime)
        try await daemon.start()
        guard listening else {
            port = 0
            return
        }
        port = try await Self.peerPort(of: daemon)
    }

    /// Stops the daemon if it runs and starts a new one on the same data directory and port.
    ///
    /// - Throws: An error when the new daemon does not start or does not listen within 10 seconds.
    func restart() async throws {
        await daemon.shutdown()
        daemon = try Self.daemon(named: name, in: directory, listeningOn: port, awakeTime: awakeTime)
        try await daemon.start()
        _ = try await Self.peerPort(of: daemon)
    }

    /// Creates a daemon that launches no supervisors.
    ///
    /// - Parameters:
    ///   - name: The name that the daemon gives Macs that pair with it.
    ///   - directory: The data directory.
    ///   - port: The port on 127.0.0.1, 0 for a free one, or `nil` for no listener.
    ///   - awakeTime: The daemon's clock that stops while this Mac sleeps.
    /// - Returns: The daemon, not started yet.
    /// - Throws: An error when the configuration is not valid.
    private static func daemon(
        named name: String,
        in directory: PoolDirectory,
        listeningOn port: UInt16?,
        awakeTime: @escaping @Sendable () -> SuspendingClock.Instant,
    ) throws -> PoolDaemon {
        let peers = port.map {
            PeerSettings(name: name, address: "127.0.0.1", port: $0, retryInterval: .milliseconds(100))
        }
        return try PoolDaemon(configuration: PoolDaemon.Configuration(
            directory: directory,
            launcher: ProcessSupervisorLauncher(executable: URL(filePath: "/usr/bin/false")),
            peers: peers,
            awakeTime: awakeTime,
            tickInterval: nil,
            logger: Logger(label: "macpool.test") { _ in SwiftLogNoOpLogHandler() },
        ))
    }

    /// Waits until a daemon listens for paired Macs.
    ///
    /// - Parameter daemon: The started daemon.
    /// - Returns: The port of its listener.
    /// - Throws: An error when the daemon does not listen within 10 seconds.
    private static func peerPort(of daemon: PoolDaemon) async throws -> UInt16 {
        let deadline = ContinuousClock.now + .seconds(10)
        var port = await daemon.peerPort
        while port == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            port = await daemon.peerPort
        }
        return try #require(port)
    }

    /// Removes the data directories.
    deinit {
        try? FileManager.default.removeItem(at: parent)
    }

    /// The data directory's path for `--data-dir`.
    var path: String {
        directory.root.path(percentEncoded: false)
    }

    /// Runs `macpool host invite` with the options and waits for its code.
    ///
    /// - Parameter options: The options after `--data-dir`.
    /// - Returns: The running invitation.
    /// - Throws: An error when the options do not parse or the command ends before it prints a code.
    func invite(_ options: String...) async throws -> RunningInvitation {
        let command = try #require(
            try Macpool.parseAsRoot(["host", "invite", "--data-dir", path] + options) as? HostInviteCommand,
        )
        return try await invite(command)
    }

    /// Runs a parsed `macpool host invite` and waits for its code.
    ///
    /// - Parameter command: The command.
    /// - Returns: The running invitation.
    /// - Throws: An error when the command ends before it prints a code.
    private func invite(_ command: HostInviteCommand) async throws -> RunningInvitation {
        let output = PrintedLines()
        let warnings = PrintedLines()
        let task = Task { try await command.perform(printing: output.append, warning: warnings.append) }
        let deadline = ContinuousClock.now + .seconds(10)
        while output.all.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let line = output.all.first, line.hasPrefix("code="),
              let code = PairingCode(String(line.dropFirst(5))) else {
            task.cancel()
            throw PoolError.connectionClosed
        }
        return RunningInvitation(code: code, output: output, warnings: warnings, task: task)
    }

    /// Creates the data directory of a client Mac inside the host's temporary directory.
    ///
    /// - Returns: The data directory. It does not exist yet.
    func clientDirectory() throws -> PoolDirectory {
        clients += 1
        return PoolDirectory(root: parent.appending(path: "client\(clients)", directoryHint: .isDirectory))
    }

    /// Pairs a new client Mac named `runner` through `host invite`.
    ///
    /// - Returns: The client's data directory.
    /// - Throws: An error when the invitation or the pairing fails.
    func pairedClient() async throws -> PoolDirectory {
        let client = try clientDirectory()
        try await pair(client)
        return client
    }

    /// Pairs a client Mac named `runner` through `host invite`.
    ///
    /// - Parameters:
    ///   - client: The client's data directory, which may hold other paired hosts.
    ///   - options: The options of `host invite` after `--data-dir`.
    /// - Throws: An error when the invitation or the pairing fails.
    func pair(_ client: PoolDirectory, inviting options: String...) async throws {
        let command = try #require(
            try Macpool.parseAsRoot(["host", "invite", "--data-dir", path] + options) as? HostInviteCommand,
        )
        let invitation = try await invite(command)
        _ = try await PoolClient.pair(using: invitation.code, name: "runner", directory: client)
        _ = try await invitation.finish()
    }

    /// Connects a paired client Mac to the daemon.
    ///
    /// - Parameter client: The client's data directory.
    /// - Returns: A connection that is ready for requests.
    /// - Throws: An error when the client has not paired with the daemon or the connection fails.
    func connect(from client: PoolDirectory) async throws -> MessageChannel {
        try await PoolClient.connect(to: TrustedHost.named(name, in: client), directory: client)
    }

    /// Returns the fingerprint of the key in a data directory.
    ///
    /// - Parameter directory: The data directory.
    /// - Returns: The fingerprint.
    /// - Throws: ``PoolError`` when the key cannot be read or created.
    static func key(of directory: PoolDirectory) throws -> KeyFingerprint {
        try KeyFingerprint(digest: MacIdentity.loadOrCreate(in: directory).keyDigest)
    }

    /// Stops the daemon.
    func stop() async {
        await daemon.shutdown()
    }
}

/// Waits up to 10 seconds for a condition.
///
/// - Parameter condition: The condition.
/// - Returns: Whether the condition held before the deadline.
func eventually(_ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

/// The lines that a command printed, in order.
final class PrintedLines: Sendable {
    /// The lines.
    private let lines = Mutex<[String]>([])

    /// Records a line.
    ///
    /// - Parameter line: The line without a line break.
    func append(_ line: String) {
        lines.withLock { $0.append(line) }
    }

    /// The lines so far.
    var all: [String] {
        lines.withLock { $0 }
    }
}

/// A run of `macpool host invite` in a task.
struct RunningInvitation {
    /// The code that the command printed.
    let code: PairingCode

    /// The lines on standard output.
    let output: PrintedLines

    /// The warnings on standard error.
    let warnings: PrintedLines

    /// The task that runs the command.
    let task: Task<Void, any Error>

    /// Waits until the command ends.
    ///
    /// - Returns: The lines that the command printed after `code=` and `expires_at=`.
    /// - Throws: The command's error.
    func finish() async throws -> [String] {
        try await task.value
        return Array(output.all.dropFirst(2))
    }
}
