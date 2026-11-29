import CryptoKit
import Foundation
import Logging
@testable import MacpoolPool
import Network
import Synchronization
import Testing

/// Tests of connections between Macs over TLS on the loopback interface.
@Suite(.timeLimit(.minutes(1)))
struct PeerConnectionTests {
    /// Serves a trusted Mac as the owner of its key after a greeting.
    @Test func servesATrustedMac() async throws {
        let fixture = try PoolFixture()
        let client = try makeIdentity()
        let clientKey = KeyFingerprint(digest: client.keyDigest)
        let hostKey = try listClients([clientKey], in: fixture.directory)
        let daemon = try await fixture.start(peers: loopbackSettings())
        let endpoint = try await loopback(listeningPort(of: daemon))

        let channel = try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey)
        try channel.send(PoolRequest.status)
        guard case let .status(summary) = try await next(channel) else {
            Issue.record("the host did not answer with its status")
            return
        }
        #expect(summary.leases.isEmpty)
        // Only a paired Mac must name an offered source. The refusal shows that the daemon serves
        // the connection for the client's key.
        try channel.send(PoolRequest.lease(fixture.terms()))
        let refusal = PoolError.invalidRequest(reason: "the host does not offer the requested source")
        #expect(try await next(channel) == .failure(refusal.description))
        let connected = fixture.logs.entries("A paired Mac connected")
        #expect(connected.map { $0.metadata["key"] } == [clientKey.rawValue])
        channel.close()
        await daemon.shutdown()
    }

    /// Refuses a Mac whose key the host does not trust.
    @Test func refusesAnUntrustedMac() async throws {
        let fixture = try PoolFixture()
        let hostKey = try listClients([randomKey()], in: fixture.directory)
        let daemon = try await fixture.start(peers: loopbackSettings())
        let endpoint = try await loopback(listeningPort(of: daemon))

        let stranger = try makeIdentity()
        let error = await #expect(throws: PoolError.self) {
            try await PoolClient.connect(to: endpoint, as: stranger, hostKey: hostKey)
        }
        guard case let .greetingFailed(_, reason)? = error else {
            Issue.record("unexpected error \(String(describing: error))")
            return
        }
        #expect(reason.contains("does not accept this Mac's key"), "\(reason)")
        #expect(fixture.logs.entries("A paired Mac connected").isEmpty)
        await daemon.shutdown()
    }

    /// Admits nobody while no list of paired clients exists.
    @Test func admitsNobodyWithoutTrustedKeys() async throws {
        let fixture = try PoolFixture()
        let daemon = try await fixture.start(peers: loopbackSettings())
        let endpoint = try await loopback(listeningPort(of: daemon))
        let hostKey = try KeyFingerprint(digest: MacIdentity.loadOrCreate(in: fixture.directory).keyDigest)

        for _ in 0 ..< 2 {
            let client = try makeIdentity()
            #expect(await refusal { () async throws(PoolError) in
                try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey)
            } != nil)
        }
        #expect(fixture.logs.entries("A paired Mac connected").isEmpty)
        await daemon.shutdown()
    }

    /// Refuses a host that presents another key than the pinned one.
    @Test func refusesAnotherHostKey() async throws {
        let fixture = try PoolFixture()
        let client = try makeIdentity()
        let hostKey = try listClients([KeyFingerprint(digest: client.keyDigest)], in: fixture.directory)
        let daemon = try await fixture.start(peers: loopbackSettings())
        let endpoint = try await loopback(listeningPort(of: daemon))
        let pinned = try KeyFingerprint(digest: makeIdentity().keyDigest)

        await #expect(throws: PoolError.hostKeyMismatch(
            path: "\(endpoint)",
            presented: hostKey.rawValue,
            expected: pinned.rawValue,
        )) {
            try await PoolClient.connect(to: endpoint, as: client, hostKey: pinned)
        }
        #expect(fixture.logs.entries("A paired Mac connected").isEmpty)
        await daemon.shutdown()
    }

    /// Refuses a client that offers no protocol version that the host speaks.
    @Test func refusesAnotherProtocolVersion() async throws {
        let fixture = try PoolFixture()
        let client = try makeIdentity()
        let hostKey = try listClients([KeyFingerprint(digest: client.keyDigest)], in: fixture.directory)
        let daemon = try await fixture.start(peers: loopbackSettings())
        let endpoint = try await loopback(listeningPort(of: daemon))

        // Without ALPN the handshake succeeds, so the host refuses after it.
        for protocols in [["macpool/2"], []] {
            #expect(await refusal { () async throws(PoolError) in
                try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey, protocols: protocols)
            } != nil, "\(protocols)")
        }
        #expect(fixture.logs.entries("A paired Mac connected").isEmpty)
        // A client that also offers version 1 gets it.
        let channel = try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey, protocols: [
            "macpool/2",
            PeerSecurity.protocolName,
        ])
        channel.close()
        await daemon.shutdown()
    }

    /// Refuses a trusted client that speaks only TLS 1.2.
    @Test func refusesTLS12() async throws {
        let fixture = try PoolFixture()
        let client = try makeIdentity()
        try listClients([KeyFingerprint(digest: client.keyDigest)], in: fixture.directory)
        let daemon = try await fixture.start(peers: loopbackSettings())
        let endpoint = try await loopback(listeningPort(of: daemon))

        let parameters = try PeerSecurity.parameters(identity: client, isServer: false) { _ in true }
        let options = try securityOptions(of: parameters)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        #expect(await !hostGreets(endpoint, using: parameters))
        #expect(fixture.logs.entries("A paired Mac connected").isEmpty)
        // The same client gets in with TLS 1.3.
        let standard = try PeerSecurity.parameters(identity: client, isServer: false) { _ in true }
        #expect(await hostGreets(endpoint, using: standard))
        await daemon.shutdown()
    }

    /// Names a client by the first certificate that it sends. A trusted certificate later in the
    /// chain admits nobody.
    @Test func refusesATrustedCertificateAfterTheFirst() async throws {
        let fixture = try PoolFixture()
        let trusted = try makeIdentity()
        try listClients([KeyFingerprint(digest: trusted.keyDigest)], in: fixture.directory)
        let daemon = try await fixture.start(peers: loopbackSettings())
        let endpoint = try await loopback(listeningPort(of: daemon))

        let stranger = try makeIdentity()
        let parameters = try PeerSecurity.parameters(identity: stranger, isServer: false) { _ in true }
        try present(stranger, then: trusted.certificate, in: parameters)
        #expect(await !hostGreets(endpoint, using: parameters))
        #expect(fixture.logs.entries("A paired Mac connected").isEmpty)
        // The trusted key gets in when it comes first.
        let standard = try PeerSecurity.parameters(identity: trusted, isServer: false) { _ in true }
        #expect(await hostGreets(endpoint, using: standard))
        await daemon.shutdown()
    }

    /// Names a host by the first certificate that it sends. The pinned certificate later in the
    /// chain does not make another Mac the host.
    @Test func refusesAHostWithThePinnedCertificateAfterTheFirst() async throws {
        let client = try makeIdentity()
        let host = try makeIdentity()
        let impostor = try makeIdentity()
        let parameters = try PeerSecurity.parameters(identity: impostor, isServer: true) { _ in true }
        try present(impostor, then: host.certificate, in: parameters)
        var greeting = try JSONEncoder().encode(HostGreeting(version: PeerSecurity.protocolVersion, role: .host))
        greeting.append(UInt8(ascii: "\n"))
        let line = greeting
        let listener = try await LoopbackListener(using: parameters) { connection in
            connection.stateUpdateHandler = { state in
                if case .ready = state {
                    connection.send(content: line, completion: .idempotent)
                }
            }
            connection.start(queue: DispatchQueue(label: "macpool.test.impostor"))
        }
        defer { listener.close() }

        let endpoint = try loopback(listener.port)
        let hostKey = KeyFingerprint(digest: host.keyDigest)
        let impostorKey = KeyFingerprint(digest: impostor.keyDigest)
        await #expect(throws: PoolError.hostKeyMismatch(
            path: "\(endpoint)",
            presented: impostorKey.rawValue,
            expected: hostKey.rawValue,
        )) {
            try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey)
        }
    }

    /// Refuses a host that greets with another protocol version.
    @Test func refusesAHostThatGreetsWithAnotherVersion() async throws {
        let client = try makeIdentity()
        let host = try makeIdentity()
        let parameters = try PeerSecurity.parameters(identity: host, isServer: true) { _ in true }
        var greeting = try JSONEncoder().encode(HostGreeting(version: 99, role: .host))
        greeting.append(UInt8(ascii: "\n"))
        let line = greeting
        let listener = try await LoopbackListener(using: parameters) { connection in
            connection.stateUpdateHandler = { state in
                if case .ready = state {
                    connection.send(content: line, completion: .idempotent)
                }
            }
            connection.start(queue: DispatchQueue(label: "macpool.test.version"))
        }
        defer { listener.close() }

        let endpoint = try loopback(listener.port)
        await #expect(throws: PoolError.protocolMismatch(path: "\(endpoint)", version: 99, role: "host")) {
            try await PoolClient.connect(to: endpoint, as: client, hostKey: KeyFingerprint(digest: host.keyDigest))
        }
    }

    /// Reads the list of paired clients during every handshake, so a change applies to the next
    /// connection. A blocked client is refused like one that the list leaves out.
    @Test func readsTrustedKeysAtEveryHandshake() async throws {
        let fixture = try PoolFixture()
        let client = try makeIdentity()
        let clientKey = KeyFingerprint(digest: client.keyDigest)
        let hostKey = try listClients([clientKey], in: fixture.directory)
        let daemon = try await fixture.start(peers: loopbackSettings())
        let endpoint = try await loopback(listeningPort(of: daemon))

        try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey).close()
        for blocked in [true, false] {
            try listClients(blocked ? [clientKey] : [], in: fixture.directory, blocked: [clientKey])
            #expect(await refusal { () async throws(PoolError) in
                try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey)
            } != nil, "blocked: \(blocked)")
        }
        try listClients([clientKey], in: fixture.directory)
        try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey).close()
        #expect(fixture.logs.entries("A paired Mac connected").count == 2)
        await daemon.shutdown()
    }

    /// Keeps serving the local socket while this Mac's key cannot be used. A missing key stays
    /// missing while a list of paired clients exists, and the listener starts once the key is
    /// back.
    @Test func keepsTheLocalSocketWithAnUnusableKey() async throws {
        let fixture = try PoolFixture()
        let daemon = try fixture.daemon(peers: loopbackSettings())
        try listClients([randomKey()], in: fixture.directory)
        let keyFile = fixture.directory.identityFile.path(percentEncoded: false)
        let key = try Data(contentsOf: URL(filePath: keyFile))
        try FileManager.default.removeItem(atPath: keyFile)
        #expect(FileManager.default.createFile(
            atPath: keyFile,
            contents: Data("not a key\n".utf8),
            attributes: [.posixPermissions: 0o600],
        ))
        try await daemon.start()

        guard case .status = try await PoolClient.send(.status, to: fixture.directory) else {
            Issue.record("the local socket did not answer")
            return
        }
        let failures = { fixture.logs.entries("The listener for paired Macs cannot start") }
        #expect(await eventually { !failures().isEmpty })
        // Several attempts fail the same way and log once.
        try await Task.sleep(for: .milliseconds(400))
        #expect(failures().count == 1)
        #expect(await daemon.peerPort == nil)

        try FileManager.default.removeItem(atPath: keyFile)
        let missing = PoolError.missingIdentity(
            path: keyFile,
            lists: [TrustList<TrustedClient>.file(in: fixture.directory).path(percentEncoded: false)],
        )
        #expect(await eventually { failures().count == 2 })
        #expect(failures().last?.metadata["reason"] == missing.description)
        try await Task.sleep(for: .milliseconds(400))
        #expect(failures().count == 2)
        #expect(!FileManager.default.fileExists(atPath: keyFile))
        #expect(await daemon.peerPort == nil)
        guard case .status = try await PoolClient.send(.status, to: fixture.directory) else {
            Issue.record("the local socket did not answer")
            return
        }

        #expect(FileManager.default.createFile(atPath: keyFile, contents: key, attributes: [.posixPermissions: 0o600]))
        _ = try await listeningPort(of: daemon)
        #expect(fixture.logs.entries("Listening for paired Macs").count == 1)
        #expect(try Data(contentsOf: URL(filePath: keyFile)) == key)
        await daemon.shutdown()
    }

    /// Starts no listener while the list of paired clients cannot be read, and admits nobody
    /// while the list cannot be read later.
    @Test func admitsNobodyWithAnUnreadableList() async throws {
        let fixture = try PoolFixture()
        let client = try makeIdentity()
        let hostKey = try listClients([KeyFingerprint(digest: client.keyDigest)], in: fixture.directory)
        let list = TrustList<TrustedClient>.file(in: fixture.directory).path(percentEncoded: false)
        let unusable = PoolError.unusableTrustList(path: list, reason: "its permissions 644 let other users in")
        #expect(chmod(list, 0o644) == 0)
        let daemon = try await fixture.start(peers: loopbackSettings())

        #expect(await eventually {
            fixture.logs.entries("The listener for paired Macs cannot start").last?.metadata["reason"]
                == unusable.description
        })
        #expect(await daemon.peerPort == nil)
        #expect(chmod(list, 0o600) == 0)
        let endpoint = try await loopback(listeningPort(of: daemon))
        try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey).close()

        #expect(chmod(list, 0o644) == 0)
        for _ in 0 ..< 2 {
            #expect(await refusal { () async throws(PoolError) in
                try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey)
            } != nil)
        }
        let unreadable = fixture.logs.entries("The list of paired clients cannot be read, so no paired Mac can connect")
        #expect(unreadable.map { $0.metadata["reason"] } == [unusable.description])
        #expect(chmod(list, 0o600) == 0)
        try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey).close()
        await daemon.shutdown()
    }

    /// Refuses a connection beyond the most that one paired Mac may hold, before the greeting.
    /// Another Mac still connects, and the first Mac connects again once one of its connections
    /// closes. The warning about the limit reaches the warning level once a minute.
    @Test func limitsConnectionsPerMac() async throws {
        let fixture = try PoolFixture()
        let client = try makeIdentity()
        let other = try makeIdentity()
        let hostKey = try listClients(
            [client, other].map { KeyFingerprint(digest: $0.keyDigest) },
            in: fixture.directory,
        )
        let daemon = try await fixture.start(peers: loopbackSettings())
        let endpoint = try await loopback(listeningPort(of: daemon))
        let connect = { (mac: MacIdentity) async -> String? in
            await refusal { () async throws(PoolError) in
                try await PoolClient.connect(to: endpoint, as: mac, hostKey: hostKey)
            }
        }

        var channels: [MessageChannel] = []
        for _ in 0 ..< PoolDaemon.connectionsPerPeer {
            try await channels.append(PoolClient.connect(to: endpoint, as: client, hostKey: hostKey))
        }
        #expect(await connect(client) == "the host refused the connection: this Mac already has 4 connections "
            + "to the host, the most it may have")
        #expect(await connect(client) != nil)
        let warnings = {
            fixture.logs.entries("A paired Mac has too many connections").count { $0.level == .warning }
        }
        #expect(warnings() == 1)
        #expect(await connect(other) == nil)

        // Freeing a place and filling it again does not bring the warning back within a minute.
        for _ in 0 ..< 3 {
            channels.removeFirst().close()
            #expect(await eventually {
                guard let channel = try? await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey) else {
                    return false
                }
                channels.append(channel)
                return true
            })
            #expect(await connect(client) != nil)
        }
        #expect(warnings() == 1)
        fixture.clock.advance(by: PeerLogRate.interval)
        #expect(await connect(client) != nil)
        #expect(warnings() == 2)
        for channel in channels {
            channel.close()
        }
        await daemon.shutdown()
    }

    /// Keeps serving the local socket while another process holds the port, and listens once
    /// the port is free. The local user's status names the problem until then.
    @Test func keepsTheLocalSocketWithABusyPort() async throws {
        let fixture = try PoolFixture()
        let holder = try await LoopbackListener()
        let daemon = try await fixture.start(peers: loopbackSettings(port: holder.port))

        guard case .status = try await PoolClient.send(.status, to: fixture.directory) else {
            Issue.record("the local socket did not answer")
            return
        }
        #expect(await eventually { !fixture.logs.entries("The listener for paired Macs cannot start").isEmpty })
        #expect(await daemon.peerPort == nil)
        guard case let .status(busy) = try await PoolClient.send(.status, to: fixture.directory) else {
            Issue.record("the local socket did not answer")
            return
        }
        let listener = try #require(busy.listener)
        #expect(listener.address == "127.0.0.1")
        #expect(listener.port == holder.port)
        #expect(listener.problem?.isEmpty == false)

        holder.close()
        #expect(try await listeningPort(of: daemon) == holder.port)
        guard case let .status(listening) = try await PoolClient.send(.status, to: fixture.directory) else {
            Issue.record("the local socket did not answer")
            return
        }
        #expect(listening.listener == ListenerSummary(address: "127.0.0.1", port: holder.port, problem: nil))
        await daemon.shutdown()
    }

    /// Reports the listener to the local user only, and no listener when the daemon serves only
    /// the local socket.
    @Test func reportsTheListenerOnlyToLocalClients() async throws {
        let fixture = try PoolFixture()
        var settings = loopbackSettings()
        settings.allowedSources = try [#require(AddressRange("127.0.0.0/8")), #require(AddressRange("::1"))]
        let daemon = try await fixture.start(peers: settings)
        let port = try await listeningPort(of: daemon)

        let local = try await PoolClient.send(.status, to: fixture.directory)
        let listener = ListenerSummary(
            address: "127.0.0.1",
            port: port,
            problem: nil,
            allowedSources: ["127.0.0.0/8", "::1/128"],
        )
        #expect(local == .status(PoolSummary(slots: 2, leases: [], queue: [], listener: listener)))
        #expect(await daemon.summary().listener == listener)
        let remote = try await fixture.pairedClient(of: daemon, owner: LeaseLedgerTests.paired("a"))
        try remote.send(PoolRequest.status)
        #expect(try await next(remote) == .status(PoolSummary(slots: 2, leases: [], queue: [])))
        await daemon.shutdown()

        let quiet = try PoolFixture()
        let localOnly = try await quiet.start()
        guard case let .status(summary) = try await PoolClient.send(.status, to: quiet.directory) else {
            Issue.record("the local socket did not answer")
            return
        }
        #expect(summary.listener == nil)
        await localOnly.shutdown()
    }

    /// Keeps serving the local socket while the address is on no interface of this Mac.
    @Test func keepsTheLocalSocketWithAnAddressOfNoInterface() async throws {
        let fixture = try PoolFixture()
        // RFC 5737 reserves 192.0.2.0/24 for documentation, so no interface has this address.
        let settings = PeerSettings(address: "192.0.2.1", port: 0, retryInterval: .milliseconds(100))
        let daemon = try await fixture.start(peers: settings)

        #expect(await eventually { !fixture.logs.entries("The listener for paired Macs cannot start").isEmpty })
        guard case let .status(summary) = try await PoolClient.send(.status, to: fixture.directory) else {
            Issue.record("the local socket did not answer")
            return
        }
        #expect(summary.listener?.address == "192.0.2.1")
        #expect(summary.listener?.problem?.isEmpty == false)
        #expect(await daemon.peerPort == nil)
        await daemon.shutdown()
    }

    /// Binds only to the loopback address in the settings. If `listeningHost(for:)` rejects the
    /// address, the listener throws before it binds.
    @Test func bindsToOneAddress() async throws {
        let host = try makeIdentity()
        for address in ["127.0.0.1", "::1"] {
            let listener = try await PeerListener(
                identity: host,
                settings: PeerSettings(address: address, port: 0),
                logger: testLogger(),
                admits: { _ in false },
            )
            // Listeners allow reuse, so a listener of another test may hold the same port at
            // another address.
            let bound = boundAddresses(port: listener.port)
            #expect(bound.contains(address) && !bound.contains("0.0.0.0") && !bound.contains("::"))
            listener.close()
            // The next listener may get the same port, so this socket must be gone first.
            #expect(await eventually { !boundAddresses(port: listener.port).contains(address) })
        }
        // If the listener skipped the parser, `127.1` would still bind only to the loopback address.
        await #expect(throws: PoolError.connection(
            path: "127.1:0",
            reason: "the listener needs a numeric IP address, such as 192.0.2.20, that is not 0.0.0.0 or :: "
                + "and has no zone",
        )) {
            _ = try await PeerListener(
                identity: host,
                settings: PeerSettings(address: "127.1", port: 0),
                logger: testLogger(),
                admits: { _ in false },
            )
        }
    }

    /// Listens on each address with its own port while another address cannot listen. Reports
    /// the addresses that listen, and opens an invitation for the port of the address it names.
    @Test func listensOnEveryAddress() async throws {
        let fixture = try PoolFixture()
        var settings = loopbackSettings()
        // RFC 5737 reserves 192.0.2.0/24 for documentation, so no interface has this address.
        settings.otherAddresses = [HostAddress(address: "::1", port: 0), HostAddress(address: "192.0.2.1", port: 0)]
        let daemon = try await fixture.start(peers: settings)
        let port = try await listeningPort(of: daemon)
        #expect(await eventually {
            let others = await daemon.summary().otherListeners
            return others.count == 2 && others[0].problem == nil && others[1].problem != nil
        })
        let summary = await daemon.summary()
        #expect(summary.listener == ListenerSummary(address: "127.0.0.1", port: port, problem: nil))
        let other = try #require(summary.otherListeners.first)
        #expect(other.address == "::1")
        // Listeners allow reuse, so the listener at 127.0.0.1 may receive the same free port.
        let bound = boundAddresses(port: other.port)
        #expect(bound.contains("::1") && !bound.contains("::"))
        #expect(summary.otherListeners.last?.address == "192.0.2.1")
        let report = try #require(await daemon.hostReport())
        #expect(report.addresses == [
            HostAddress(address: "127.0.0.1", port: port),
            HostAddress(address: "::1", port: other.port),
        ])

        let local = try await PoolClient.connect(to: fixture.directory)
        // The longer form of ::1 names the same listener.
        try local.send(PoolRequest.invite(address: "0:0:0:0:0:0:0:1", priorityCeiling: 0, mayHost: false))
        guard case let .invitation(code, _) = try await next(local) else {
            Issue.record("the daemon opened no invitation")
            return
        }
        #expect(code.address == "0:0:0:0:0:0:0:1")
        #expect(code.port == other.port)
        let root = try ShortDirectory()
        let client = PoolDirectory(root: root.url.appending(path: "pool", directoryHint: .isDirectory))
        _ = try await PoolClient.pair(using: code, name: "mini", directory: client)
        #expect(try TrustedHost.paired(in: client).map(\.port) == [other.port])
        local.close()

        let missing = try await PoolClient.connect(to: fixture.directory)
        try missing.send(PoolRequest.invite(address: "192.0.2.1", priorityCeiling: 0, mayHost: false))
        guard case let .failure(message) = try await next(missing) else {
            Issue.record("the daemon opened an invitation on an address where it does not listen")
            return
        }
        #expect(message.contains("the host does not listen for paired Macs on 192.0.2.1:0: "))
        missing.close()
        await daemon.shutdown()
    }

    /// Listens on one port at two addresses, and refuses a second listener at the same address and
    /// port.
    @Test func sharesAPortBetweenAddresses() async throws {
        let host = try makeIdentity()
        let first = try await PeerListener(
            identity: host,
            settings: PeerSettings(address: "127.0.0.1", port: 0),
            logger: testLogger(),
            admits: { _ in false },
        )
        defer { first.close() }
        let settings = PeerSettings(address: "127.0.0.1", port: first.port)
        let second = try await PeerListener(
            identity: host,
            settings: settings,
            endpoint: HostAddress(address: "::1", port: first.port),
            logger: testLogger(),
            admits: { _ in false },
        )
        defer { second.close() }
        // A listener of another test may hold the same port at a third address.
        #expect(Set(boundAddresses(port: first.port)).isSuperset(of: ["127.0.0.1", "::1"]))
        await #expect(throws: PoolError.self) {
            _ = try await PeerListener(identity: host, settings: settings, logger: testLogger(), admits: { _ in false })
        }
    }

    /// Accepts numeric addresses and normalizes IPv6 addresses. Rejects host names, unspecified
    /// addresses, IPv6 zones, and IPv4 addresses that differ from their canonical dotted form.
    @Test func readsListenerAddresses() {
        let accepted = [
            "127.0.0.1": "127.0.0.1",
            "::1": "::1",
            "192.0.2.20": "192.0.2.20",
            "2001:db8::20": "2001:db8::20",
            "2001:DB8:0:0:0:0:0:20": "2001:db8::20",
        ]
        for (address, host) in accepted {
            #expect(PeerListener.listeningHost(for: address).map { "\($0)" } == host, "\(address)")
            #expect(PeerSettings.isValidAddress(address), "\(address)")
        }
        for address in [
            "",
            " 127.0.0.1",
            "localhost",
            "example.local",
            "0.0.0.0",
            "::",
            "0:0:0:0:0:0:0:0",
            "::ffff:0.0.0.0",
            "127.1",
            "1",
            "127.000.000.001",
            "fe80::1%lo0",
        ] {
            #expect(PeerListener.listeningHost(for: address) == nil, "\(address)")
            #expect(!PeerSettings.isValidAddress(address), "\(address)")
        }
    }

    /// Closes a new connection while the most handshakes run. A handshake that fails or runs out
    /// of time frees its place.
    @Test(arguments: PlaceLimits.both)
    func limitsHandshakesThatRunAtOnce(limits: PlaceLimits) async throws {
        let host = try makeIdentity()
        let client = try makeIdentity()
        let hostKey = KeyFingerprint(digest: host.keyDigest)
        let clientKey = KeyFingerprint(digest: client.keyDigest)
        let logs = LogRecorder()
        let listener = try await PeerListener(
            identity: host,
            settings: loopbackSettings(),
            logger: testLogger(logs),
            admits: { $0 == clientKey },
            handshakeTimeout: .seconds(3),
            handshakeLimit: limits.total,
            sourceHandshakeLimit: limits.source,
        )
        defer { listener.close() }
        let endpoint = try loopback(listener.port)
        let parameters = try PeerSecurity.parameters(identity: client, isServer: false) { $0 == hostKey }

        // The host closes a stranger's connection only after the failed handshake left its place.
        for _ in 0 ..< 3 {
            let stranger = try makeIdentity()
            let strangerParameters = try PeerSecurity.parameters(identity: stranger, isServer: false) { _ in true }
            let channel = try await MessageChannel.connect(to: endpoint, using: strangerParameters)
            #expect(await (try? channel.receive(HostGreeting.self)) == nil)
            channel.close()
        }
        // The client may see the end of its connection just before the host's handler for the
        // failed handshake runs.
        try await Task.sleep(for: .milliseconds(200))
        let silent = try await [
            MessageChannel.connect(to: endpoint, using: .tcp),
            MessageChannel.connect(to: endpoint, using: .tcp),
        ]
        #expect(await refusesAtOnce(endpoint, using: parameters))
        // Only a refusal at the source's limit names one address.
        let warned = !logs.entries("Too many handshakes from one address").isEmpty
        #expect(warned == (limits.source < limits.total))
        for channel in silent {
            #expect(await finishes(within: .seconds(10)) { _ = try? await channel.receive(HostGreeting.self) })
            channel.close()
        }
        let channel = try await MessageChannel.connect(to: endpoint, using: parameters)
        var connections = listener.connections.makeAsyncIterator()
        let peer = try #require(await connections.next())
        #expect(peer.fingerprint == clientKey)
        peer.channel.close()
        channel.close()
    }

    /// Writes one info line per minute about the connections of one paired Mac, and debug lines
    /// in between.
    @Test func limitsConnectionLines() async throws {
        let fixture = try PoolFixture()
        let client = try makeIdentity()
        let hostKey = try listClients([KeyFingerprint(digest: client.keyDigest)], in: fixture.directory)
        let daemon = try await fixture.start(peers: loopbackSettings())
        let endpoint = try await loopback(listeningPort(of: daemon))
        let levels = { fixture.logs.entries("A paired Mac connected").map(\.level) }
        for _ in 0 ..< 2 {
            try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey).close()
        }
        #expect(await eventually { levels() == [.info, .debug] })
        fixture.clock.advance(by: PeerLogRate.interval)
        try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey).close()
        #expect(await eventually { levels() == [.info, .debug, .info] })
        await daemon.shutdown()
    }

    /// Writes a line at its full level once a minute and at the debug level in between. Each kind
    /// of line and each key has its own time, and the rate forgets times older than a minute.
    @Test func ratesPeerLogLines() throws {
        let key = try #require(KeyFingerprint(String(repeating: "0123456789abcdef", count: 4)))
        let other = try #require(KeyFingerprint(String(repeating: "fedcba9876543210", count: 4)))
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let interval = PeerLogRate.interval
        var rate = PeerLogRate()
        #expect(rate.level(of: .connected(key), full: .info, at: start) == .info)
        #expect(rate.level(of: .connected(key), full: .info, at: start + interval - 1) == .debug)
        #expect(rate.level(of: .connected(other), full: .info, at: start + interval - 1) == .info)
        #expect(rate.level(of: .tooManyConnections(key), full: .warning, at: start + interval - 1) == .warning)
        #expect(rate.level(of: .connected(key), full: .info, at: start + interval) == .info)
        #expect(rate.times.count == 3)
        #expect(rate.level(of: .tooManyPairings, full: .warning, at: start + 3 * interval) == .warning)
        #expect(rate.times.keys.elementsEqual([.tooManyPairings]))
    }

    /// Writes a line at its full level again after the clock went back.
    @Test func ratesPeerLogLinesAfterTheClockWentBack() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var rate = PeerLogRate()
        #expect(rate.level(of: .tooManyPairings, full: .warning, at: start) == .warning)
        #expect(rate.level(of: .tooManyPairings, full: .warning, at: start - 3600) == .warning)
        #expect(rate.level(of: .tooManyPairings, full: .warning, at: start - 3599) == .debug)
    }

    /// Cancels the timer of a handshake when the outcome settles, in either order, and frees the
    /// handshake's place once. A successful handshake keeps its place until the owner releases it,
    /// and a second release frees nothing.
    @Test func settlesAHandshakeOnce() throws {
        let count = HandshakeCount(limit: 1, sourceLimit: 1)
        let source = try HandshakeSource.ipv4(#require(IPv4Address("192.0.2.20")))
        let armedFirst = try HandshakeOutcome(count.take(from: source))
        let timer = Task { _ = try? await Task.sleep(for: .seconds(60)) }
        armedFirst.arm(timer)
        #expect(!timer.isCancelled)
        #expect(armedFirst.settle())
        #expect(timer.isCancelled)
        #expect(!armedFirst.settle())
        #expect(armedFirst.succeed() == nil)

        let settledFirst = try HandshakeOutcome(count.take(from: source))
        #expect(settledFirst.settle())
        let late = Task { _ = try? await Task.sleep(for: .seconds(60)) }
        settledFirst.arm(late)
        #expect(late.isCancelled)

        let succeeded = try HandshakeOutcome(count.take(from: source))
        let place = try #require(succeeded.succeed())
        #expect(!succeeded.settle())
        #expect(throws: HandshakeRefusal.full) { try count.take(from: source) }
        place.release()
        place.release()
        let next = try count.take(from: source)
        #expect(throws: HandshakeRefusal.full) { try count.take(from: source) }
        next.release()
    }

    /// Counts an IPv4 address alone and an IPv4-mapped address as its IPv4 address. Counts an
    /// address in a listener's /64 alone and another IPv6 address by its /64. Counts every
    /// link-local address of an interface as one source.
    @Test func findsHandshakeSources() throws {
        let listener = NWEndpoint.Host("2001:db8:1:2::10")
        let source = { (address: String) in
            HandshakeSource(.hostPort(host: NWEndpoint.Host(address), port: 7373), listeners: [listener])
        }
        let ipv4 = try HandshakeSource.ipv4(#require(IPv4Address("192.0.2.20")))
        #expect(source("192.0.2.20") == ipv4)
        // Network parses the text of a mapped address as IPv4, so the test builds the IPv6 form.
        let mapped = try #require(IPv6Address("::ffff:192.0.2.20"))
        #expect(HandshakeSource(.hostPort(host: .ipv6(mapped), port: 7373), listeners: [listener]) == ipv4)
        let withInterface = try #require(IPv4Address("192.0.2.20%lo0"))
        #expect(HandshakeSource(.hostPort(host: .ipv4(withInterface), port: 7373), listeners: [listener]) == ipv4)
        #expect(try source("2001:db8:1:2::20") == .ipv6(#require(IPv6Address("2001:db8:1:2::20"))))
        #expect(try source("2001:db8:1:2::21") == .ipv6(#require(IPv6Address("2001:db8:1:2::21"))))
        let outside = try HandshakeSource.ipv6Network(#require(IPv6Address("2001:db8:1:3::")))
        #expect(source("2001:db8:1:3:4:5:6:7") == outside)
        #expect(source("2001:db8:1:3::9") == outside)
        // These addresses differ from the ones above only from the ninth byte on, so a key
        // longer than /64 would split them.
        #expect(source("2001:db8:1:3:ff00::1") == outside)
        #expect(try source("2001:db8:1:2:ff00::1") == .ipv6(#require(IPv6Address("2001:db8:1:2:ff00::1"))))
        #expect(source("fe80::1%lo0") == .linkLocal(interface: "lo0"))
        #expect(source("fe80::2%lo0") == .linkLocal(interface: "lo0"))
        // An IPv4 listener has no /64 of its own.
        let fromIPv4 = HandshakeSource(.hostPort(host: "2001:db8:1:2::20", port: 1), listeners: ["192.0.2.10"])
        #expect(try fromIPv4 == .ipv6Network(#require(IPv6Address("2001:db8:1:2::"))))
        #expect(HandshakeSource(.hostPort(host: .name("example.local", nil), port: 1), listeners: [listener]) == nil)
        #expect(HandshakeSource(.unix(path: "/tmp/peer.sock"), listeners: [listener]) == nil)
    }

    /// Finds the same source of an IPv6 address whichever listener of a daemon accepts it. One
    /// address then can't hold more places by connecting to another listener.
    @Test func findsOneHandshakeSourceForSeveralListeners() throws {
        let neighbor = NWEndpoint.hostPort(host: "2001:db8:1:2::20", port: 7373)
        let alone = try HandshakeSource.ipv6(#require(IPv6Address("2001:db8:1:2::20")))
        #expect(HandshakeSource(neighbor, listeners: ["192.0.2.10", "2001:db8:1:2::10"]) == alone)
        #expect(HandshakeSource(neighbor, listeners: ["2001:db8:1:2::10", "2001:db8:9:9::10"]) == alone)
        let stranger = NWEndpoint.hostPort(host: "2001:db8:1:3::20", port: 7373)
        let network = try HandshakeSource.ipv6Network(#require(IPv6Address("2001:db8:1:3::")))
        #expect(HandshakeSource(stranger, listeners: ["192.0.2.10", "2001:db8:1:2::10"]) == network)
    }

    /// Gives the daemon's listener the limits that the documentation states.
    @Test func keepsTheDocumentedHandshakeLimits() {
        #expect(PeerListener.handshakeLimit == 16)
        #expect(PeerListener.sourceHandshakeLimit == 4)
    }

    /// Limits places in total and per source, with the total limit first. A refused connection
    /// takes no place. A release frees both counts once, and a source without places has no entry.
    @Test func countsPlacesPerSource() throws {
        let count = HandshakeCount(limit: 3, sourceLimit: 2)
        let first = try HandshakeSource.ipv4(#require(IPv4Address("192.0.2.20")))
        let second = try HandshakeSource.ipv4(#require(IPv4Address("192.0.2.21")))
        let third = try HandshakeSource.ipv4(#require(IPv4Address("192.0.2.22")))
        let firstPlaces = try [count.take(from: first), count.take(from: first)]
        #expect(throws: HandshakeRefusal.sourceFull) { try count.take(from: first) }
        // The refused connection took no place, so another source gets the last one.
        let secondPlace = try count.take(from: second)
        #expect(throws: HandshakeRefusal.full) { try count.take(from: first) }
        #expect(throws: HandshakeRefusal.full) { try count.take(from: third) }
        #expect(count.sourceCount == 2)

        firstPlaces[0].release()
        firstPlaces[0].release()
        let thirdPlace = try count.take(from: third)
        #expect(throws: HandshakeRefusal.full) { try count.take(from: first) }
        firstPlaces[1].release()
        #expect(count.sourceCount == 2)
        secondPlace.release()
        thirdPlace.release()
        #expect(count.sourceCount == 0)

        // The second release of a place freed nothing, so the counts start from zero again.
        let again = try [count.take(from: first), count.take(from: first)]
        #expect(throws: HandshakeRefusal.sourceFull) { try count.take(from: first) }
        let last = try count.take(from: second)
        #expect(throws: HandshakeRefusal.full) { try count.take(from: third) }
        for place in again + [last] {
            place.release()
        }
        #expect(count.sourceCount == 0)
    }

    /// Closes a connection beyond the most places of one source before its handshake. Warns once
    /// a minute while the source stays at its limit, and admits the source after a place frees.
    @Test func limitsHandshakesFromOneSource() async throws {
        let host = try makeIdentity()
        let client = try makeIdentity()
        let hostKey = KeyFingerprint(digest: host.keyDigest)
        let clientKey = KeyFingerprint(digest: client.keyDigest)
        let logs = LogRecorder()
        let clock = TestClock()
        let listener = try await PeerListener(
            identity: host,
            settings: loopbackSettings(),
            logger: testLogger(logs),
            now: { clock.now },
            admits: { $0 == clientKey },
            // The silent connections must keep their places until the last refusal, however
            // slowly a loaded Mac runs the test. Closing them frees the places sooner.
            handshakeTimeout: .seconds(40),
        )
        defer { listener.close() }
        let endpoint = try loopback(listener.port)
        let parameters = try PeerSecurity.parameters(identity: client, isServer: false) { $0 == hostKey }
        let refused = { await refusesAtOnce(endpoint, using: parameters) }
        let warnings = { logs.entries("Too many handshakes from one address") }

        var silent: [MessageChannel] = []
        for _ in 0 ..< 4 {
            try await silent.append(MessageChannel.connect(to: endpoint, using: .tcp))
        }
        #expect(await refused())
        #expect(await refused())
        #expect(warnings().map(\.level) == [.warning, .debug])
        #expect(warnings().allSatisfy { $0.metadata["address"]?.hasPrefix("127.0.0.1:") == true })
        clock.advance(by: PeerLogRate.interval)
        #expect(await refused())
        #expect(warnings().map(\.level) == [.warning, .debug, .warning])

        for channel in silent {
            channel.close()
        }
        #expect(await eventually(within: .seconds(15)) {
            guard let channel = try? await MessageChannel.connect(to: endpoint, using: parameters) else {
                return false
            }
            channel.close()
            return true
        })
    }

    /// Closes a connection from outside the allowed sources before its handshake and warns once a
    /// minute. Admits a connection from inside them.
    @Test func admitsOnlyTheAllowedSources() async throws {
        let host = try makeIdentity()
        let client = try makeIdentity()
        let hostKey = KeyFingerprint(digest: host.keyDigest)
        let clientKey = KeyFingerprint(digest: client.keyDigest)
        let parameters = try PeerSecurity.parameters(identity: client, isServer: false) { $0 == hostKey }
        let logs = LogRecorder()
        var elsewhere = loopbackSettings()
        elsewhere.allowedSources = try [#require(AddressRange("192.0.2.0/24"))]
        let refusing = try await PeerListener(
            identity: host,
            settings: elsewhere,
            logger: testLogger(logs),
            admits: { $0 == clientKey },
        )
        defer { refusing.close() }
        let refused = try loopback(refusing.port)
        #expect(await refusesAtOnce(refused, using: parameters))
        #expect(await refusesAtOnce(refused, using: parameters))
        let warnings = logs.entries("Refused a connection from outside the allowed sources")
        #expect(warnings.map(\.level) == [.warning, .debug])
        #expect(warnings.allSatisfy { $0.metadata["address"]?.hasPrefix("127.0.0.1:") == true })

        var loopbackOnly = loopbackSettings()
        loopbackOnly.allowedSources = try [
            #require(AddressRange("192.0.2.0/24")),
            #require(AddressRange("127.0.0.0/8")),
        ]
        let admitting = try await PeerListener(
            identity: host,
            settings: loopbackOnly,
            logger: testLogger(),
            admits: { $0 == clientKey },
        )
        defer { admitting.close() }
        let channel = try await MessageChannel.connect(to: loopback(admitting.port), using: parameters)
        defer { channel.close() }
        var connections = admitting.connections.makeAsyncIterator()
        #expect(try #require(await connections.next()).fingerprint == clientKey)
    }

    /// Frees a connection's place when its owner releases it, while the connection stays open.
    @Test(arguments: PlaceLimits.both)
    func freesAPlaceWhenItsOwnerReleasesIt(limits: PlaceLimits) async throws {
        let host = try makeIdentity()
        let client = try makeIdentity()
        let hostKey = KeyFingerprint(digest: host.keyDigest)
        let clientKey = KeyFingerprint(digest: client.keyDigest)
        let listener = try await PeerListener(
            identity: host,
            settings: loopbackSettings(),
            logger: testLogger(),
            admits: { $0 == clientKey },
            handshakeLimit: limits.total,
            sourceHandshakeLimit: limits.source,
        )
        defer { listener.close() }
        let endpoint = try loopback(listener.port)
        let parameters = try PeerSecurity.parameters(identity: client, isServer: false) { $0 == hostKey }
        var connections = listener.connections.makeAsyncIterator()
        var channels: [MessageChannel] = []
        for _ in 0 ..< 3 {
            try await channels.append(MessageChannel.connect(to: endpoint, using: parameters))
            let peer = try #require(await connections.next())
            peer.place.release()
            channels.append(peer.channel)
        }
        for channel in channels {
            channel.close()
        }
    }

    /// Closes a connection whose handshake finishes after the stream of connections ended, and
    /// frees its place.
    @Test(arguments: PlaceLimits.both)
    func freesAPlaceAfterTheStreamEnded(limits: PlaceLimits) async throws {
        let host = try makeIdentity()
        let client = try makeIdentity()
        let hostKey = KeyFingerprint(digest: host.keyDigest)
        let clientKey = KeyFingerprint(digest: client.keyDigest)
        let listener = try await PeerListener(
            identity: host,
            settings: loopbackSettings(),
            logger: testLogger(),
            admits: { $0 == clientKey },
            handshakeLimit: limits.total,
            sourceHandshakeLimit: limits.source,
        )
        defer { listener.close() }
        // Cancelling the task that reads the stream ends the stream while the listener accepts.
        let reader = Task {
            for await _ in listener.connections {}
        }
        reader.cancel()
        await reader.value
        let endpoint = try loopback(listener.port)
        let parameters = try PeerSecurity.parameters(identity: client, isServer: false) { $0 == hostKey }
        for _ in 0 ..< 3 {
            #expect(await eventually {
                guard let channel = try? await MessageChannel.connect(to: endpoint, using: parameters) else {
                    return false
                }
                defer { channel.close() }
                return await (try? channel.receive(HostGreeting.self)) == nil
            })
        }
    }

    /// Frees the place of a connection that finished its handshake without ALPN, after the
    /// listener closed it.
    @Test(arguments: PlaceLimits.both)
    func freesAPlaceWithoutALPN(limits: PlaceLimits) async throws {
        let host = try makeIdentity()
        let client = try makeIdentity()
        let hostKey = KeyFingerprint(digest: host.keyDigest)
        let clientKey = KeyFingerprint(digest: client.keyDigest)
        let listener = try await PeerListener(
            identity: host,
            settings: loopbackSettings(),
            logger: testLogger(),
            admits: { $0 == clientKey },
            handshakeLimit: limits.total,
            sourceHandshakeLimit: limits.source,
        )
        defer { listener.close() }
        let endpoint = try loopback(listener.port)
        let withoutALPN = try PeerSecurity.parameters(identity: client, protocols: [], isServer: false) {
            $0 == hostKey
        }
        for _ in 0 ..< 3 {
            #expect(await eventually {
                guard let channel = try? await MessageChannel.connect(to: endpoint, using: withoutALPN) else {
                    return false
                }
                defer { channel.close() }
                return await (try? channel.receive(HostGreeting.self)) == nil
            })
        }
        let parameters = try PeerSecurity.parameters(identity: client, isServer: false) { $0 == hostKey }
        let channel = try await MessageChannel.connect(to: endpoint, using: parameters)
        var connections = listener.connections.makeAsyncIterator()
        let peer = try #require(await connections.next())
        #expect(peer.fingerprint == clientKey)
        peer.place.release()
        peer.channel.close()
        channel.close()
    }

    /// Keeps the places of connections that wait while the daemon is busy, and closes a fifth
    /// connection from one address before its handshake. The daemon frees the places once it
    /// decides.
    @Test func holdsPlacesWhileTheDaemonIsBusy() async throws {
        let fixture = try PoolFixture()
        let client = try makeIdentity()
        let hostKey = try listClients([KeyFingerprint(digest: client.keyDigest)], in: fixture.directory)
        let daemon = try await fixture.start(peers: loopbackSettings())
        let endpoint = try await loopback(listeningPort(of: daemon))
        let parameters = try PeerSecurity.parameters(identity: client, isServer: false) { $0 == hostKey }
        // The daemon logs this line while it decides about the first connection. Waiting in the
        // logger keeps the daemon's actor busy until the test signals.
        let busy = DispatchSemaphore(value: 0)
        fixture.logs.whenLogged("A paired Mac connected") { busy.wait() }
        defer { busy.signal() }

        var channels: [MessageChannel] = []
        for _ in 0 ..< 4 {
            try await channels.append(MessageChannel.connect(to: endpoint, using: parameters))
        }
        #expect(await refusesAtOnce(endpoint, using: parameters))
        #expect(fixture.logs.entries("Too many handshakes from one address").map(\.level) == [.warning])
        busy.signal()
        #expect(await eventually {
            guard let channel = try? await MessageChannel.connect(to: endpoint, using: parameters) else {
                return false
            }
            channels.append(channel)
            return true
        })
        for channel in channels {
            channel.close()
        }
        await daemon.shutdown()
    }

    /// Keeps serving the local socket and opens no listener for paired Macs while the process may
    /// open fewer than 1024 files. A request for an invitation names the reason.
    @Test func keepsTheLocalSocketWithFewOpenFiles() async throws {
        let fixture = try PoolFixture()
        let daemon = try fixture.daemon(peers: loopbackSettings())
        try await daemon.start(openFileLimit: 512)

        let reason = "the daemon may open only 512 files, and the listener for paired Macs needs 1024"
        let failures = { fixture.logs.entries("The listener for paired Macs cannot start") }
        #expect(await eventually { !failures().isEmpty })
        #expect(failures().map { $0.metadata["reason"] } == [reason])
        guard case .status = try await PoolClient.send(.status, to: fixture.directory) else {
            Issue.record("the local socket did not answer")
            return
        }
        let refusal = PoolError.invalidRequest(reason: "the host does not listen for paired Macs: \(reason)")
        await #expect(throws: PoolError.daemonRefused(message: refusal.description)) {
            try await PoolClient.send(.invite(address: "127.0.0.1"), to: fixture.directory)
        }
        // Several attempts fail the same way and log once.
        try await Task.sleep(for: .milliseconds(400))
        #expect(failures().count == 1)
        #expect(await daemon.peerPort == nil)
        await daemon.shutdown()
    }

    /// Refuses the new connections of a blocked key and closes its open connection at the next
    /// request.
    @Test func closesABlockedKeyAtItsNextRequest() async throws {
        let fixture = try PoolFixture()
        let client = try makeIdentity()
        let clientKey = KeyFingerprint(digest: client.keyDigest)
        let hostKey = try listClients([clientKey], in: fixture.directory)
        let daemon = try await fixture.start(peers: loopbackSettings())
        let endpoint = try await loopback(listeningPort(of: daemon))
        let open = try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey)

        try listClients([clientKey], in: fixture.directory, blocked: [clientKey])
        #expect(await refusal { () async throws(PoolError) in
            try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey)
        } != nil)
        try open.send(PoolRequest.status)
        #expect(try await next(open) == RevocationTests.notAccepted)
        #expect(try await isClosed(open))
        await daemon.shutdown()
    }

    /// Closes the connection of a revoked Mac at once and refuses its new connections.
    @Test func revokesAConnectedMac() async throws {
        let fixture = try PoolFixture()
        let client = try makeIdentity()
        let clientKey = KeyFingerprint(digest: client.keyDigest)
        let hostKey = try listClients([clientKey], in: fixture.directory)
        let daemon = try await fixture.start(peers: loopbackSettings())
        let endpoint = try await loopback(listeningPort(of: daemon))
        let open = try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey)

        let revoked = try await PoolClient.send(.revoke(key: clientKey.shortKey), to: fixture.directory)
        #expect(revoked == .revoked(PairedMac(name: "client", key: clientKey), connections: 1, leases: 0))
        #expect(try await next(open) == RevocationTests.notAccepted)
        #expect(try await isClosed(open))
        #expect(await refusal { () async throws(PoolError) in
            try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey)
        } != nil)
        await daemon.shutdown()
    }

    /// Refuses new connections of a revoked Mac while the daemon keeps a block that it could not
    /// save.
    @Test func refusesAMacWithAnUnsavedBlock() async throws {
        let fixture = try PoolFixture()
        let client = try makeIdentity()
        let clientKey = KeyFingerprint(digest: client.keyDigest)
        let hostKey = try listClients([clientKey], in: fixture.directory)
        let daemon = try await fixture.start(peers: loopbackSettings())
        let endpoint = try await loopback(listeningPort(of: daemon))
        let open = try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey)
        try RevocationTests.setImmutable(true, listIn: fixture.directory)
        defer { try? RevocationTests.setImmutable(false, listIn: fixture.directory) }

        await #expect(throws: PoolError.self) {
            try await PoolClient.send(.revoke(key: clientKey.shortKey), to: fixture.directory)
        }
        #expect(try await next(open) == RevocationTests.notAccepted)
        #expect(try await isClosed(open))
        try RevocationTests.setImmutable(false, listIn: fixture.directory)
        #expect(await refusal { () async throws(PoolError) in
            try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey)
        } != nil)
        #expect(try TrustList<TrustedClient>.load(from: fixture.directory)[clientKey]?.isBlocked == false)
        await daemon.shutdown()
    }

    /// Admits nobody while the list of paired clients or its directory has an access control
    /// list, and leaves the list in place.
    @Test func admitsNobodyWhileTheListHasAnAccessControlList() async throws {
        let fixture = try PoolFixture()
        let client = try makeIdentity()
        let hostKey = try listClients([KeyFingerprint(digest: client.keyDigest)], in: fixture.directory)
        let daemon = try await fixture.start(peers: loopbackSettings())
        let endpoint = try await loopback(listeningPort(of: daemon))
        let connect = {
            await refusal { () async throws(PoolError) in
                try await PoolClient.connect(to: endpoint, as: client, hostKey: hostKey)
            }
        }
        let file = TrustList<TrustedClient>.file(in: fixture.directory)
        let trust = fixture.directory.trustDirectory

        #expect(await connect() == nil)
        for place in [file, trust] {
            try await MacIdentityTests.changeMode("+a", "everyone allow read", place.pathWithoutTrailingSlash)
            #expect(await connect() != nil, "\(place)")
            #expect(try accessControlList(at: place) == .accessControlList, "\(place)")
            try await MacIdentityTests.changeMode("-N", place.pathWithoutTrailingSlash)
            #expect(await connect() == nil, "\(place)")
        }
        await daemon.shutdown()
    }

    /// Delivers the bytes and the end of the stream over TLS by closing the connection.
    @Test func finishesSendingOverTLS() async throws {
        let host = try makeIdentity()
        let client = try makeIdentity()
        let hostKey = KeyFingerprint(digest: host.keyDigest)
        let clientKey = KeyFingerprint(digest: client.keyDigest)
        let listener = try await PeerListener(
            identity: host,
            settings: loopbackSettings(),
            logger: testLogger(),
            admits: { $0 == clientKey },
        )
        defer { listener.close() }
        let parameters = try PeerSecurity.parameters(identity: client, isServer: false) { $0 == hostKey }
        let channel = try await MessageChannel.connect(to: loopback(listener.port), using: parameters)
        var connections = listener.connections.makeAsyncIterator()
        let peer = try #require(await connections.next())
        #expect(peer.fingerprint == clientKey)

        let clientStream = try channel.takeStream()
        let serverStream = try peer.channel.takeStream()
        let payload = Data((0 ..< 300_000).map { UInt8(truncatingIfNeeded: $0) })
        try await serverStream.send(payload)
        try await serverStream.finishSending()
        // If the end does not arrive, the watchdog ends the read after 10 seconds.
        let start = ContinuousClock.now
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(10))
            clientStream.close()
        }
        #expect(await clientStream.read(count: payload.count) == payload)
        #expect(try await clientStream.receive() == nil)
        watchdog.cancel()
        #expect(ContinuousClock.now - start < .seconds(10))
        await #expect(throws: PoolError.self) {
            try await serverStream.receive()
        }
        clientStream.close()
        serverStream.close()
    }

    /// Reads a client's next request only after the replies to the previous one left, so a
    /// client that stops reading stops its own requests too.
    @Test func waitsForRepliesBeforeTheNextRequest() async throws {
        let fixture = try PoolFixture()
        let daemon = try await fixture.start()
        let client = try await PoolClient.connect(to: fixture.directory).takeStream()
        // Padding makes each request 2 KiB. Once the replies back up, fewer than 200 such
        // requests fill the sockets and the daemon's read buffer, so 1000 leave a wide margin.
        // Few requests keep the daemon's work small, so tests that run beside this one keep
        // their timing.
        var line = try MessageCoding.encoder.encode(PoolRequest.status)
        line.append(Data(repeating: UInt8(ascii: " "), count: 2048))
        line.append(UInt8(ascii: "\n"))
        let count = 1000
        let requests = Data(Array(repeating: line, count: count).joined())
        let sending = Task { try? await client.send(requests) }
        #expect(await !finishes(within: .milliseconds(500)) { await sending.value })
        var replies = Data()
        var lineBreaks = 0
        while lineBreaks < count, let chunk = try? await client.receive() {
            replies.append(chunk)
            lineBreaks += chunk.count { $0 == UInt8(ascii: "\n") }
        }
        let lines = replies.split(separator: UInt8(ascii: "\n"))
        #expect(lines.count == count)
        #expect(try lines.allSatisfy { line in
            if case .status = try MessageCoding.decoder.decode(PoolReply.self, from: Data(line)) {
                true
            } else {
                false
            }
        })
        #expect(await finishes(within: .seconds(10)) { await sending.value })
        client.close()
        await daemon.shutdown()
    }
}

/// Lists the local addresses of this process's unconnected TCP sockets on a port.
///
/// The test reads the sockets themselves, because the settings say only what the listener asked
/// for. Darwin has no `SO_ACCEPTCONN`. A socket without a peer therefore stands for a listening
/// one.
///
/// - Parameter port: The TCP port.
/// - Returns: The numeric addresses, in the order of the file descriptors.
func boundAddresses(port: UInt16) -> [String] {
    var addresses: [String] = []
    for descriptor in 0 ..< getdtablesize() {
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFSOCK else {
            continue
        }
        var type: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_TYPE, &type, &size) == 0, type == SOCK_STREAM else {
            continue
        }
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        var service = [CChar](repeating: 0, count: Int(NI_MAXSERV))
        let converted = withUnsafeMutablePointer(to: &storage) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                var peerLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
                guard getpeername(descriptor, address, &peerLength) != 0,
                      getsockname(descriptor, address, &length) == 0
                else {
                    return false
                }
                let flags = NI_NUMERICHOST | NI_NUMERICSERV
                return getnameinfo(
                    address,
                    length,
                    &host,
                    socklen_t(host.count),
                    &service,
                    socklen_t(service.count),
                    flags,
                ) == 0
            }
        }
        guard converted, text(of: service) == "\(port)" else {
            continue
        }
        addresses.append(text(of: host))
    }
    return addresses
}

/// Converts a NUL-terminated C string in a buffer to a string.
///
/// - Parameter buffer: The buffer.
/// - Returns: The text before the first NUL.
private func text(of buffer: [CChar]) -> String {
    String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

/// The handshake limits of a listener in a test.
///
/// Every test connection comes from 127.0.0.1. A test that runs with both values of ``both``
/// therefore checks that the total count and the source's count each get the place back.
struct PlaceLimits: Sendable, CustomTestStringConvertible {
    /// The most connections that hold a place.
    let total: Int

    /// The most of those connections from one source.
    let source: Int

    /// Limits where the total one binds first and limits where the source's one binds first.
    static let both = [PlaceLimits(total: 2, source: 4), PlaceLimits(total: 16, source: 2)]

    /// The limits in the test's name.
    var testDescription: String {
        "\(total) places, \(source) per source"
    }
}

/// Connects and reports whether the host closed the connection before it was ready.
///
/// A host that closes the connection makes it fail with an error from Network. A host that
/// leaves the connection open makes the client give up after `timeout` instead, with a reason
/// that names the timeout. The difference shows a prompt refusal without measuring time.
///
/// - Parameters:
///   - endpoint: The host's endpoint.
///   - parameters: The client's TLS parameters.
///   - timeout: The client's longest wait.
/// - Returns: Whether the connection failed, and failed for a reason other than the client's
///   timeout.
func refusesAtOnce(
    _ endpoint: NWEndpoint,
    using parameters: NWParameters,
    timeout: Duration = .seconds(5),
) async -> Bool {
    do throws(PoolError) {
        let channel = try await MessageChannel.connect(to: endpoint, using: parameters, timeout: timeout)
        channel.close()
        return false
    } catch {
        guard case let .connection(_, reason) = error else {
            return false
        }
        return reason != "no answer within \(timeout)"
    }
}

/// Creates settings that listen on 127.0.0.1 and retry quickly.
///
/// - Parameter port: The port, or 0 for a free one.
/// - Returns: The settings.
func loopbackSettings(port: UInt16 = 0) -> PeerSettings {
    PeerSettings(address: "127.0.0.1", port: port, retryInterval: .milliseconds(100))
}

/// Creates the host's key unless it exists, and replaces the host's list of paired clients.
///
/// The key comes first, because the pool creates no key while a list of paired Macs exists.
///
/// - Parameters:
///   - keys: The fingerprints of the clients' keys.
///   - directory: The host's data directory.
///   - blocked: The keys that the host refuses.
/// - Returns: The fingerprint of the host's key.
/// - Throws: ``PoolError`` when the key or the list cannot be written.
@discardableResult
func listClients(
    _ keys: [KeyFingerprint],
    in directory: PoolDirectory,
    blocked: Set<KeyFingerprint> = [],
) throws(PoolError) -> KeyFingerprint {
    let host = try MacIdentity.loadOrCreate(in: directory)
    var clients = TrustList<TrustedClient>()
    for key in keys {
        clients.insert(TrustedClient(
            key: key,
            name: "client",
            pairedAt: Date(),
            isBlocked: blocked.contains(key),
        ))
    }
    try clients.save(to: directory)
    return KeyFingerprint(digest: host.keyDigest)
}

/// A listener on 127.0.0.1 that holds a port or stands in for a host.
private final class LoopbackListener: Sendable {
    /// The underlying listener.
    private let listener: NWListener

    /// The port that the listener holds.
    let port: UInt16

    /// Starts listening on a free port and waits until the listener is ready.
    ///
    /// - Parameters:
    ///   - parameters: The parameters of the listener. The initializer sets their local endpoint.
    ///   - accept: Handles each new connection. By default it closes the connection.
    /// - Throws: An error when the listener cannot start.
    init(
        using parameters: NWParameters = .tcp,
        accept: @escaping @Sendable (NWConnection) -> Void = { $0.cancel() },
    ) async throws {
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = accept
        let failure: String? = await withCheckedContinuation { ready in
            let once = ResumeOnce(ready)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.resume(returning: nil)
                case let .failed(error), let .waiting(error):
                    once.resume(returning: "\(error)")
                default:
                    break
                }
            }
            listener.start(queue: DispatchQueue(label: "macpool.test.holder"))
        }
        if let failure {
            listener.cancel()
            throw PoolError.connection(path: "127.0.0.1", reason: failure)
        }
        self.listener = listener
        port = try #require(listener.port?.rawValue)
    }

    /// Frees the port.
    func close() {
        listener.cancel()
    }
}

/// Returns the TLS options of parameters that ``PeerSecurity`` made, so a test can change them.
///
/// - Parameter parameters: Parameters from ``PeerSecurity/parameters(identity:protocols:isServer:admits:)``.
/// - Returns: The options.
/// - Throws: An error when the parameters carry no TLS.
private func securityOptions(of parameters: NWParameters) throws -> sec_protocol_options_t {
    let tls = try #require(parameters.defaultProtocolStack.applicationProtocols.first as? NWProtocolTLS.Options)
    return tls.securityProtocolOptions
}

/// Makes a connection send an identity's certificate followed by another certificate.
///
/// - Parameters:
///   - identity: The key that the connection proves, and the first certificate.
///   - certificate: The certificate that follows it.
///   - parameters: Parameters from ``PeerSecurity/parameters(identity:protocols:isServer:admits:)``.
/// - Throws: An error when Network rejects the chain.
private func present(_ identity: MacIdentity, then certificate: SecCertificate, in parameters: NWParameters) throws {
    let secIdentity = try identity.secIdentity()
    let chain = [identity.certificate, certificate] as CFArray
    let local = try #require(sec_identity_create_with_certificates(secIdentity, chain))
    try sec_protocol_options_set_local_identity(securityOptions(of: parameters), local)
}

/// Connects with the given parameters and reports whether the host greeted.
///
/// - Parameters:
///   - endpoint: The host.
///   - parameters: The client's parameters.
/// - Returns: Whether a greeting arrived within 10 seconds.
private func hostGreets(_ endpoint: NWEndpoint, using parameters: NWParameters) async -> Bool {
    guard let channel = try? await MessageChannel.connect(to: endpoint, using: parameters) else {
        return false
    }
    let watchdog = Task {
        try? await Task.sleep(for: .seconds(10))
        channel.close()
    }
    defer {
        watchdog.cancel()
        channel.close()
    }
    return await (try? channel.receive(HostGreeting.self)) != nil
}

/// Creates a key for a Mac that exists only in the test.
///
/// - Returns: The identity. Its key file does not exist.
/// - Throws: ``PoolError`` when the certificate cannot be built.
func makeIdentity() throws(PoolError) -> MacIdentity {
    try MacIdentity(privateKey: P256.Signing.PrivateKey(), file: URL(filePath: "/nonexistent/identity.pem"))
}

/// Names a port of 127.0.0.1.
///
/// - Parameter port: A port number other than 0.
/// - Returns: The endpoint.
/// - Throws: An error when the port is 0.
func loopback(_ port: UInt16) throws -> NWEndpoint {
    try .hostPort(host: .ipv4(.loopback), port: #require(NWEndpoint.Port(rawValue: port)))
}

/// Waits until a daemon listens for paired Macs.
///
/// - Parameters:
///   - daemon: The daemon to poll.
///   - timeout: The longest wait.
/// - Returns: The port.
/// - Throws: An error when the daemon does not listen in time.
func listeningPort(of daemon: PoolDaemon, within timeout: Duration = .seconds(10)) async throws -> UInt16 {
    let deadline = ContinuousClock.now + timeout
    var port = await daemon.peerPort
    while port == nil, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
        port = await daemon.peerPort
    }
    return try #require(port)
}

/// Finds what lets other users reach a file or directory.
///
/// - Parameter place: The file or directory.
/// - Returns: The exposure, or `nil` when there is none.
/// - Throws: ``PoolError`` when the file cannot be opened or inspected.
private func accessControlList(at place: URL) throws(PoolError) -> FileExposure? {
    let descriptor = open(place.pathWithoutTrailingSlash, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else {
        throw .systemCall("opening", place)
    }
    defer { close(descriptor) }
    return try FileExposure.find(in: descriptor, of: place)
}

/// Connects and returns why the connection failed.
///
/// - Parameter connect: Opens the connection.
/// - Returns: The reason of a failed connection or greeting, the description of another error, or
///   `nil` when the connection opened.
func refusal(_ connect: () async throws(PoolError) -> MessageChannel) async -> String? {
    do {
        try await connect().close()
        return nil
    } catch let .connection(_, reason), let .greetingFailed(_, reason) {
        return reason
    } catch {
        return error.description
    }
}
