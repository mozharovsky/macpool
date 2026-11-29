import CryptoKit
import Foundation
@testable import MacpoolPool
import Testing

/// Tests of the lists of paired Macs and of the short keys that people compare.
struct TrustListTests {
    /// Writes a list that only the owner can read and reads the same records back.
    @Test func savesAndLoadsAList() throws {
        let root = try ShortDirectory()
        let directory = PoolDirectory(root: root.url.appending(path: "pool", directoryHint: .isDirectory))
        #expect(!TrustList<TrustedClient>.exists(in: directory))
        #expect(try TrustList<TrustedClient>.load(from: directory) == TrustList())

        var clients = TrustList<TrustedClient>()
        clients.insert(client("runner"))
        clients.insert(client("builder", isBlocked: true))
        clients.insert(TrustedClient(
            key: randomKey(),
            name: "trusted",
            pairedAt: Date(timeIntervalSince1970: 1_800_000_000),
            isBlocked: false,
            priorityCeiling: 3,
        ))
        try clients.save(to: directory)
        var hosts = TrustList<TrustedHost>()
        hosts.insert(TrustedHost(
            key: randomKey(),
            name: "example",
            address: "example.local",
            port: 7373,
            pairedAt: Date(timeIntervalSince1970: 1_800_000_000),
        ))
        try hosts.save(to: directory)

        #expect(TrustList<TrustedClient>.exists(in: directory))
        #expect(try TrustList<TrustedClient>.load(from: directory) == clients)
        #expect(try TrustList<TrustedHost>.load(from: directory) == hosts)
        let file = TrustList<TrustedClient>.file(in: directory).path(percentEncoded: false)
        #expect(try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int == 0o600)
        let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(filePath: file))) as? [String: Any]
        #expect(stored?["version"] as? Int == 1)
        let first = (stored?["macs"] as? [[String: Any]])?.first
        #expect(first?["key"] as? String == clients.records.first?.key.rawValue)
        #expect(first?["blocked"] as? Bool == false)
        #expect(first?["paired_at"] as? String == "2027-01-15T08:00:00Z")
        #expect(first?["priority_ceiling"] as? Int == 0)
        #expect((stored?["macs"] as? [[String: Any]])?.last?["priority_ceiling"] as? Int == 3)
        let trust = directory.trustDirectory.path(percentEncoded: false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: trust).sorted() == ["clients.json", "hosts.json"])
    }

    /// Finds a paired host by its short key or full key before any name, and by a name that only
    /// one host has.
    @Test func findsAHostByKeyOrName() throws {
        let root = try ShortDirectory()
        let directory = PoolDirectory(root: root.url.appending(path: "pool", directoryHint: .isDirectory))
        let pairedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let first = TrustedHost(key: randomKey(), name: "lab", address: "192.0.2.10", port: 7373, pairedAt: pairedAt)
        let second = TrustedHost(key: randomKey(), name: "lab", address: "192.0.2.11", port: 7373, pairedAt: pairedAt)
        let desk = TrustedHost(key: randomKey(), name: "desk", address: "192.0.2.12", port: 7373, pairedAt: pairedAt)
        // A host may choose a name that looks like another host's short key.
        let imitation = TrustedHost(
            key: randomKey(),
            name: first.key.shortKey,
            address: "192.0.2.13",
            port: 7373,
            pairedAt: pairedAt,
        )
        var hosts = TrustList<TrustedHost>()
        for host in [first, second, desk, imitation] {
            hosts.insert(host)
        }
        try hosts.save(to: directory)

        #expect(try TrustedHost.named(first.key.shortKey, in: directory) == first)
        #expect(try TrustedHost.named(second.key.rawValue, in: directory) == second)
        #expect(try TrustedHost.named("desk", in: directory) == desk)
        let ambiguous = "2 paired hosts have the name lab. Give the host's short key from macpool pool list"
        #expect(throws: PoolError.invalidRequest(reason: ambiguous)) {
            try TrustedHost.named("lab", in: directory)
        }
        let unknown = "no paired host has the name or key attic. macpool pool list shows the paired hosts"
        #expect(throws: PoolError.invalidRequest(reason: unknown)) {
            try TrustedHost.named("attic", in: directory)
        }
    }

    /// Finds the host that this Mac paired with when a placed host has the same name, and fails
    /// when the name still matches two hosts.
    @Test func prefersTheDirectlyPairedHostOfAName() throws {
        let root = try ShortDirectory()
        let directory = PoolDirectory(root: root.url.appending(path: "pool", directoryHint: .isDirectory))
        let pairedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let coordinator = randomKey()
        let direct = TrustedHost(key: randomKey(), name: "hub", address: "192.0.2.10", port: 7373, pairedAt: pairedAt)
        var hosts = TrustList<TrustedHost>()
        for (index, name) in ["hub", "mini", "mini"].enumerated() {
            var placed = TrustedHost(
                key: randomKey(),
                name: name,
                address: "192.0.2.\(20 + index)",
                port: 7373,
                pairedAt: pairedAt,
            )
            placed.introducedBy = coordinator
            hosts.insert(placed)
        }
        hosts.insert(direct)
        try hosts.save(to: directory)

        #expect(try TrustedHost.named("hub", in: directory) == direct)
        let ambiguous = "2 paired hosts have the name mini. Give the host's short key from macpool pool list"
        #expect(throws: PoolError.invalidRequest(reason: ambiguous)) {
            try TrustedHost.named("mini", in: directory)
        }

        var twin = direct
        twin.key = randomKey()
        hosts.insert(twin)
        try hosts.save(to: directory)
        #expect(throws: PoolError.invalidRequest(reason: ambiguous.replacingOccurrences(of: "mini", with: "hub"))) {
            try TrustedHost.named("hub", in: directory)
        }
    }

    /// Records the host that a coordinator placed a lease on with the coordinator, and changes
    /// only the address and port of a host that the list already names.
    @Test func recordsAPlacedHost() throws {
        let root = try ShortDirectory()
        let directory = PoolDirectory(root: root.url.appending(path: "pool", directoryHint: .isDirectory))
        let key = randomKey()
        let coordinator = randomKey()
        let placed = PlacedHost(name: "mini", key: key, address: "192.0.2.10", port: 7373)
        let host = try TrustedHost.introduce(placed, by: coordinator, in: directory)
        #expect(host.name == "mini")
        #expect(host.introducedBy == coordinator)
        #expect(try TrustedHost.paired(in: directory).map(\.key) == [key])
        #expect(try TrustedHost.named(key.shortKey, in: directory).introducedBy == coordinator)

        var moved = placed
        moved.name = "renamed"
        moved.address = "192.0.2.11"
        try TrustedHost.introduce(moved, by: randomKey(), in: directory)
        let record = try #require(try TrustedHost.paired(in: directory).first)
        #expect(record.name == "mini")
        #expect(record.address == "192.0.2.11")
        #expect(record.introducedBy == coordinator)
        #expect(try TrustedHost.paired(in: directory).count == 1)

        moved.address = "example host"
        #expect(throws: PoolError.self) { try TrustedHost.introduce(moved, by: coordinator, in: directory) }
    }

    /// Keeps a host that this Mac paired with as paired when a coordinator places a lease on it.
    @Test func keepsAPairedHostWhenACoordinatorPlacesALease() throws {
        let root = try ShortDirectory()
        let directory = PoolDirectory(root: root.url.appending(path: "pool", directoryHint: .isDirectory))
        let key = randomKey()
        var hosts = TrustList<TrustedHost>()
        hosts.insert(TrustedHost(key: key, name: "lab", address: "192.0.2.10", port: 7373, pairedAt: Date()))
        try hosts.save(to: directory)
        let placed = PlacedHost(name: "mini", key: key, address: "192.0.2.10", port: 7373)
        #expect(try TrustedHost.introduce(placed, by: randomKey(), in: directory).introducedBy == nil)
        let text = try String(contentsOf: TrustList<TrustedHost>.file(in: directory), encoding: .utf8)
        #expect(!text.contains("introduced_by"))
    }

    /// Moves the time of a placed host's record to the latest placement, and keeps the time of a
    /// pairing.
    @Test func refreshesAPlacedHostOnEachPlacement() throws {
        let root = try ShortDirectory()
        let directory = PoolDirectory(root: root.url.appending(path: "pool", directoryHint: .isDirectory))
        let long = Date(timeIntervalSince1970: 1_700_000_000)
        var placedRecord = TrustedHost(
            key: randomKey(),
            name: "mini",
            address: "192.0.2.10",
            port: 7373,
            pairedAt: long,
        )
        placedRecord.introducedBy = randomKey()
        let paired = TrustedHost(key: randomKey(), name: "lab", address: "192.0.2.11", port: 7373, pairedAt: long)
        var hosts = TrustList<TrustedHost>()
        hosts.insert(placedRecord)
        hosts.insert(paired)
        try hosts.save(to: directory)

        let coordinator = randomKey()
        for record in [placedRecord, paired] {
            let placed = PlacedHost(name: record.name, key: record.key, address: record.address, port: record.port)
            try TrustedHost.introduce(placed, by: coordinator, in: directory)
        }
        let records = try TrustedHost.paired(in: directory)
        #expect(records.map { $0.pairedAt > long } == [true, false])
    }

    /// Removes placed hosts that the list still holds unchanged, and keeps paired hosts and
    /// records that a placement changed.
    @Test func forgetsUnchangedPlacedHosts() throws {
        let root = try ShortDirectory()
        let directory = PoolDirectory(root: root.url.appending(path: "pool", directoryHint: .isDirectory))
        let long = Date(timeIntervalSince1970: 1_700_000_000)
        let coordinator = randomKey()
        var idle = TrustedHost(key: randomKey(), name: "idle", address: "192.0.2.10", port: 7373, pairedAt: long)
        idle.introducedBy = coordinator
        var busy = TrustedHost(key: randomKey(), name: "busy", address: "192.0.2.11", port: 7373, pairedAt: long)
        busy.introducedBy = coordinator
        let paired = TrustedHost(key: randomKey(), name: "lab", address: "192.0.2.12", port: 7373, pairedAt: long)
        var hosts = TrustList<TrustedHost>()
        for record in [idle, busy, paired] {
            hosts.insert(record)
        }
        try hosts.save(to: directory)
        let placed = PlacedHost(name: busy.name, key: busy.key, address: busy.address, port: busy.port)
        try TrustedHost.introduce(placed, by: coordinator, in: directory)

        #expect(try TrustedHost.forget([idle, busy, paired], in: directory) == [idle])
        #expect(try TrustedHost.paired(in: directory).map(\.name) == ["busy", "lab"])
        #expect(try TrustedHost.forget([idle], in: directory).isEmpty)
    }

    /// Keeps the change of an update that waits for the lock while another update runs.
    @Test func keepsAChangeThatWaitsForTheLock() throws {
        let root = try ShortDirectory()
        let directory = PoolDirectory(root: root.url.appending(path: "pool", directoryHint: .isDirectory))
        let first = TrustedHost(key: randomKey(), name: "first", address: "192.0.2.10", port: 7373, pairedAt: Date())
        let other = TrustedHost(key: randomKey(), name: "other", address: "192.0.2.11", port: 7373, pairedAt: Date())
        let finished = DispatchSemaphore(value: 0)
        try TrustList<TrustedHost>.update(in: directory) { hosts throws(PoolError) in
            DispatchQueue.global().async {
                _ = try? TrustList<TrustedHost>.update(in: directory) { $0.insert(other) }
                finished.signal()
            }
            // Without the lock, the other update saves its record meanwhile, and this save drops it.
            Thread.sleep(forTimeInterval: 0.3)
            hosts.insert(first)
        }
        #expect(finished.wait(timeout: .now() + 10) == .success)
        #expect(try TrustedHost.paired(in: directory).map(\.name) == ["first", "other"])
    }

    /// Removes one host and leaves the list alone for a key that it does not hold.
    @Test func removesAHost() throws {
        let root = try ShortDirectory()
        let directory = PoolDirectory(root: root.url.appending(path: "pool", directoryHint: .isDirectory))
        let pairedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let lab = TrustedHost(key: randomKey(), name: "lab", address: "192.0.2.10", port: 7373, pairedAt: pairedAt)
        let desk = TrustedHost(key: randomKey(), name: "desk", address: "192.0.2.12", port: 7373, pairedAt: pairedAt)
        var hosts = TrustList<TrustedHost>()
        hosts.insert(lab)
        hosts.insert(desk)
        try hosts.save(to: directory)

        try TrustedHost.remove(lab.key, from: directory)
        #expect(try TrustedHost.paired(in: directory) == [desk])
        try TrustedHost.remove(randomKey(), from: directory)
        #expect(try TrustedHost.paired(in: directory) == [desk])
    }

    /// Reads a record without a priority ceiling with a ceiling of 0.
    @Test func readsRecordsWithoutACeiling() throws {
        let root = try ShortDirectory()
        let directory = PoolDirectory(root: root.url.appending(path: "pool", directoryHint: .isDirectory))
        try Self.saveRecord(withCeiling: 4, in: directory) { record in
            #expect(record.removeValue(forKey: "priority_ceiling") as? Int == 4)
        }
        #expect(try TrustList<TrustedClient>.load(from: directory).records.map(\.priorityCeiling) == [0])
    }

    /// Refuses a list with a negative priority ceiling. A build that does not know ceilings would
    /// read the record with a ceiling of 0.
    @Test func refusesANegativeCeiling() throws {
        let root = try ShortDirectory()
        let directory = PoolDirectory(root: root.url.appending(path: "pool", directoryHint: .isDirectory))
        try Self.saveRecord(withCeiling: 0, in: directory) { record in
            record["priority_ceiling"] = -5
        }
        let error = #expect(throws: PoolError.self) {
            try TrustList<TrustedClient>.load(from: directory)
        }
        guard case let .unusableTrustList(_, reason)? = error else {
            Issue.record("unexpected error \(String(describing: error))")
            return
        }
        #expect(reason.contains("The priority ceiling -5 is below 0."))
    }

    /// Saves a list with one client record and changes the record in the file.
    ///
    /// - Parameters:
    ///   - priorityCeiling: The ceiling of the saved record.
    ///   - directory: The data directory.
    ///   - change: The change of the record's JSON object.
    /// - Throws: An error when the list cannot be saved or the file cannot be read or written.
    static func saveRecord(
        withCeiling priorityCeiling: Int,
        in directory: PoolDirectory,
        change: (inout [String: Any]) -> Void,
    ) throws {
        var clients = TrustList<TrustedClient>()
        clients.insert(TrustedClient(
            key: randomKey(),
            name: "runner",
            pairedAt: Date(),
            isBlocked: false,
            priorityCeiling: priorityCeiling,
        ))
        try clients.save(to: directory)
        let file = TrustList<TrustedClient>.file(in: directory)
        var stored = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var macs = try #require(stored["macs"] as? [[String: Any]])
        change(&macs[0])
        stored["macs"] = macs
        try JSONSerialization.data(withJSONObject: stored).write(to: file)
    }

    /// Keeps one record per key and admits only clients that are not blocked.
    @Test func keepsOneRecordPerKey() {
        var clients = TrustList<TrustedClient>()
        let runner = client("runner")
        let builder = client("builder")
        clients.insert(runner)
        clients.insert(builder)
        var blocked = runner
        blocked.isBlocked = true
        clients.insert(blocked)
        #expect(clients.records == [blocked, builder])
        #expect(clients[runner.key] == blocked)
        #expect(clients.admittedKeys == [builder.key])
    }

    /// Refuses lists that other users could read or replace, and never changes them.
    @Test func refusesUnsafeLists() throws {
        let root = try ShortDirectory()
        let directory = PoolDirectory(root: root.url.appending(path: "pool", directoryHint: .isDirectory))
        var clients = TrustList<TrustedClient>()
        clients.insert(client("runner"))
        try clients.save(to: directory)
        let manager = FileManager.default
        let file = TrustList<TrustedClient>.file(in: directory).path(percentEncoded: false)
        let refusal = { (reason: String) in PoolError.unusableTrustList(path: file, reason: reason) }

        #expect(chmod(file, 0o644) == 0)
        #expect(throws: refusal("its permissions 644 let other users in")) {
            try TrustList<TrustedClient>.load(from: directory)
        }
        #expect(chmod(file, 0o600) == 0)

        let elsewhere = root.url.appending(path: "elsewhere.json").path(percentEncoded: false)
        try manager.moveItem(atPath: file, toPath: elsewhere)
        try manager.createSymbolicLink(atPath: file, withDestinationPath: elsewhere)
        #expect(throws: refusal("it is a symbolic link")) {
            try TrustList<TrustedClient>.load(from: directory)
        }
        try manager.removeItem(atPath: file)
        try manager.createDirectory(atPath: file, withIntermediateDirectories: false)
        #expect(throws: refusal("it is not a regular file")) {
            try TrustList<TrustedClient>.load(from: directory)
        }
        try manager.removeItem(atPath: file)
        try manager.moveItem(atPath: elsewhere, toPath: file)
        #expect(try TrustList<TrustedClient>.load(from: directory) == clients)

        let trust = directory.trustDirectory.pathWithoutTrailingSlash
        #expect(chmod(trust, 0o750) == 0)
        #expect(throws: PoolError.insecureDirectory(path: trust, reason: "its permissions 750 let other users in")) {
            try TrustList<TrustedClient>.load(from: directory)
        }
        let after = try manager.attributesOfItem(atPath: trust)[.posixPermissions] as? Int
        #expect(after == 0o750)
    }

    /// Refuses a file with another format version, a key listed twice, or contents that are no
    /// list.
    @Test func refusesUnreadableContents() throws {
        let root = try ShortDirectory()
        let directory = PoolDirectory(root: root.url.appending(path: "pool", directoryHint: .isDirectory))
        try TrustList<TrustedClient>().save(to: directory)
        let file = TrustList<TrustedClient>.file(in: directory)
        let path = file.path(percentEncoded: false)
        let key = randomKey()
        let record = #"{"key":"\#(key)","name":"runner","paired_at":"2027-01-15T08:00:00Z","blocked":false}"#

        try Data(#"{"version":2,"macs":[]}"#.utf8).write(to: file)
        #expect(throws: PoolError.unusableTrustList(
            path: path,
            reason: "it has format version 2, and this build reads only version 1",
        )) {
            try TrustList<TrustedClient>.load(from: directory)
        }

        try Data(#"{"version":1,"macs":[\#(record)]}"#.utf8).write(to: file)
        #expect(try TrustList<TrustedClient>.load(from: directory)[key]?.name == "runner")
        try Data(#"{"version":1,"macs":[\#(record),\#(record)]}"#.utf8).write(to: file)
        #expect(throws: PoolError.unusableTrustList(path: path, reason: "it lists the key \(key) twice")) {
            try TrustList<TrustedClient>.load(from: directory)
        }

        for contents in [#"[]"#, #"{"version":1}"#, #"{"version":1,"macs":[{"key":"ABC"}]}"#] {
            try Data(contents.utf8).write(to: file)
            #expect(throws: PoolError.self, "\(contents)") {
                try TrustList<TrustedClient>.load(from: directory)
            }
        }
    }

    /// Replaces a symbolic link at the list's path with the list and leaves the link's target
    /// alone.
    @Test func replacesALinkInsteadOfItsTarget() throws {
        let root = try ShortDirectory()
        let directory = PoolDirectory(root: root.url.appending(path: "pool", directoryHint: .isDirectory))
        try TrustList<TrustedClient>().save(to: directory)
        let path = TrustList<TrustedClient>.file(in: directory).path(percentEncoded: false)
        let target = root.url.appending(path: "target.json").path(percentEncoded: false)
        try Data("target\n".utf8).write(to: URL(filePath: target))
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)

        var list = TrustList<TrustedClient>()
        let record = client("runner")
        list.insert(record)
        try list.save(to: directory)

        #expect(try String(contentsOfFile: target, encoding: .utf8) == "target\n")
        var status = stat()
        #expect(lstat(path, &status) == 0)
        #expect(status.st_mode & S_IFMT == S_IFREG)
        #expect(status.st_mode & 0o777 == 0o600)
        #expect(try TrustList<TrustedClient>.load(from: directory)[record.key] == record)
    }

    /// Refuses to read or write a list file larger than the limit.
    @Test func limitsTheSizeOfLists() throws {
        let root = try ShortDirectory()
        let directory = PoolDirectory(root: root.url.appending(path: "pool", directoryHint: .isDirectory))
        try TrustList<TrustedClient>().save(to: directory)
        let file = TrustList<TrustedClient>.file(in: directory)
        let path = file.path(percentEncoded: false)
        let limit = TrustList<TrustedClient>.byteLimit
        let empty = #"{"version":1,"macs":[]}"#
        let full = empty + String(repeating: " ", count: limit - empty.utf8.count)

        try Data(full.utf8).write(to: file)
        #expect(try TrustList<TrustedClient>.load(from: directory).records.isEmpty)
        try Data((full + " ").utf8).write(to: file)
        #expect(throws: PoolError.unusableTrustList(
            path: path,
            reason: "it has more than \(limit) bytes, the most that the pool reads",
        )) {
            try TrustList<TrustedClient>.load(from: directory)
        }

        try TrustList<TrustedClient>().save(to: directory)
        var list = TrustList<TrustedClient>()
        while list.records.count < 2000 {
            list.insert(client(String(repeating: "n", count: PairedMac.maximumNameLength)))
        }
        let error = #expect(throws: PoolError.self) {
            try list.save(to: directory)
        }
        guard case let .unusableTrustList(failed, reason)? = error else {
            Issue.record("unexpected error \(String(describing: error))")
            return
        }
        #expect(failed == path)
        #expect(reason.hasPrefix("it would have "))
        #expect(reason.hasSuffix(" bytes, and the pool reads at most \(limit)"))
        #expect(try TrustList<TrustedClient>.load(from: directory).records.isEmpty)
    }

    /// Shows the first 80 bits of a fingerprint in base32. Logs name a paired client by the same
    /// text.
    @Test func showsAShortKey() throws {
        let key = try #require(KeyFingerprint("a0a1a2a3a4a5a6a7a8a9" + String(repeating: "f", count: 44)))
        #expect(key.shortKey == "ucq2-fi5e-uwtk-pkfj")
        #expect(LeaseOwner.client(key).description == "client ucq2-fi5e-uwtk-pkfj")
        let encoded = try JSONEncoder().encode([key])
        #expect(try JSONDecoder().decode([KeyFingerprint].self, from: encoded) == [key])
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([KeyFingerprint].self, from: Data(#"["A0"]"#.utf8))
        }
    }

    /// Encodes the test vectors of RFC 4648 in lowercase and without padding.
    @Test func encodesBase32() {
        let vectors = ["": "", "f": "my", "fo": "mzxq", "foo": "mzxw6", "foob": "mzxw6yq", "fooba": "mzxw6ytb"]
        for (input, output) in vectors {
            #expect(Base32.encode(Array(input.utf8)) == output, "\(input)")
        }
        #expect(Base32.encode(Array("foobar".utf8)) == "mzxw6ytboi")
    }
}

/// Creates the record of a client with a new key.
///
/// - Parameters:
///   - name: The client's name.
///   - isBlocked: Whether the host refuses the client.
/// - Returns: The record, paired at a fixed time.
func client(_ name: String, isBlocked: Bool = false) -> TrustedClient {
    TrustedClient(
        key: randomKey(),
        name: name,
        pairedAt: Date(timeIntervalSince1970: 1_800_000_000),
        isBlocked: isBlocked,
    )
}

/// Creates the fingerprint of a new key.
///
/// - Returns: The fingerprint.
func randomKey() -> KeyFingerprint {
    KeyFingerprint(digest: MacIdentity.keyDigest(of: P256.Signing.PrivateKey().publicKey))
}
