public import Foundation

/// The identifier of a lease, eight lowercase hexadecimal digits.
///
/// The daemon names the lease's clone and supervisor socket after it, so the type accepts only
/// identifiers that are safe as file names.
public struct LeaseID: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    /// The identifier's text.
    public let rawValue: String

    /// Checks an identifier's text.
    ///
    /// - Parameter rawValue: The text, such as `1a2b3c4d`.
    /// - Returns: `nil` when the text is not eight lowercase hexadecimal digits.
    public init?(_ rawValue: String) {
        guard rawValue.utf8.count == 8, rawValue.utf8.allSatisfy(Self.isLowercaseHexDigit) else {
            return nil
        }
        self.rawValue = rawValue
    }

    /// Creates a random identifier.
    ///
    /// - Returns: An identifier from 32 random bits.
    public static func random() -> LeaseID {
        // String(_:radix:) writes lowercase digits, so the padded text is always a valid identifier.
        let text = String(UInt32.random(in: .min ... .max), radix: 16)
        return LeaseID(unchecked: String(repeating: "0", count: 8 - text.count) + text)
    }

    /// Wraps text that the caller already checked.
    ///
    /// - Parameter rawValue: Eight lowercase hexadecimal digits.
    private init(unchecked rawValue: String) {
        self.rawValue = rawValue
    }

    /// Decodes an identifier and rejects malformed text.
    ///
    /// - Parameter decoder: The decoder to read from.
    /// - Throws: `DecodingError.dataCorrupted` when the text is not a valid identifier.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let id = LeaseID(text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "not a lease identifier: \(text)")
        }
        self = id
    }

    /// Encodes the identifier as its text.
    ///
    /// - Parameter encoder: The encoder to write to.
    /// - Throws: An error when the encoder rejects the value.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// The identifier's text.
    public var description: String {
        rawValue
    }

    /// Orders identifiers by their text.
    ///
    /// - Parameters:
    ///   - lhs: The first identifier.
    ///   - rhs: The second identifier.
    /// - Returns: Whether the first identifier sorts before the second.
    public static func < (lhs: LeaseID, rhs: LeaseID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Reports whether a byte is an ASCII digit or a lowercase letter from `a` to `f`.
    ///
    /// - Parameter byte: The UTF-8 byte to check.
    /// - Returns: Whether the byte is a lowercase hexadecimal digit.
    private static func isLowercaseHexDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a") ... UInt8(ascii: "f"))
            .contains(byte)
    }
}

/// When the daemon boots a leased VM again after it stopped.
public enum RestartPolicy: String, Codable, Sendable, CaseIterable {
    /// Any stop ends the lease.
    case never

    /// A VM that failed to boot, stopped with an error, or lost its supervisor boots again. A
    /// shutdown from inside the guest ends the lease.
    case onFailure = "on-failure"

    /// Every stop that the lease did not ask for boots the VM again, including a shutdown from
    /// inside the guest.
    case always
}

/// What a client asks for when it requests a lease.
public struct LeaseTerms: Codable, Sendable, Equatable {
    /// The longest time to live that a lease accepts, in seconds, which is seven days.
    public static let maximumTimeToLive = 7 * 24 * 3600

    /// The longest boot timeout that a lease accepts, in seconds, which is one day.
    public static let maximumBootTimeout = 24 * 3600

    /// The stopped bundle that the daemon clones for the lease.
    ///
    /// A client on the daemon's socket sends the bundle's absolute path. A paired client sends a
    /// name that the host offers, and the daemon replaces it with that bundle's path.
    public var source: String

    /// The lease's time to live in seconds, from 1 to ``maximumTimeToLive``.
    ///
    /// The lease expires this long after its VM first becomes ready, and each renewal moves the
    /// expiry to this long after the renewal.
    public var timeToLive: Int

    /// The queue priority. Requests with a higher priority get a slot first, and requests with the
    /// same priority get one in arrival order.
    public var priority: Int

    /// When the daemon boots the VM again after it stopped.
    public var restartPolicy: RestartPolicy

    /// The absolute path of a host directory that the guest mounts, or `nil` for none.
    public var sharedDirectory: String?

    /// Whether the guest can only read the shared directory.
    ///
    /// The value matters only with a ``sharedDirectory``.
    public var sharedDirectoryIsReadOnly: Bool

    /// The longest wait for each boot's address, SSH server, and credential rotation, in seconds,
    /// from 1 to ``maximumBootTimeout``.
    public var bootTimeout: Int

    /// Whether the lease outlives the client's connection once the VM is ready.
    ///
    /// The daemon ends an attached lease when its client disconnects. It ends a detached lease
    /// only on release or expiry, and it ends both kinds when the client disconnects before the
    /// VM is first ready, because the client then never learned the lease's identifier.
    public var detached: Bool

    /// The identifier that names the request when the client sends it again, or `nil`.
    ///
    /// A client that lost its connection while the request waited sends the same terms again on
    /// a new connection. The daemon then gives the waiting request to the new connection instead
    /// of queuing a second one. Only the Mac that sent the request can take it over.
    public var requestID: UUID?

    /// The JSON keys of the terms.
    private enum CodingKeys: String, CodingKey {
        /// The `source` key.
        case source
        /// The `ttl_seconds` key.
        case timeToLive = "ttl_seconds"
        /// The `priority` key.
        case priority
        /// The `restart` key.
        case restartPolicy = "restart"
        /// The `shared_directory` key. It holds the path of a writable share.
        case sharedDirectory = "shared_directory"
        /// The `read_only_shared_directory` key. It holds the path of a read-only share.
        ///
        /// If a daemon from before read-only shares receives this key, it ignores the key and
        /// boots the guest without a share. A flag beside `shared_directory` would instead make
        /// that daemon share the directory writable.
        case readOnlySharedDirectory = "read_only_shared_directory"
        /// The `boot_timeout_seconds` key.
        case bootTimeout = "boot_timeout_seconds"
        /// The `detached` key.
        case detached
        /// The `request_id` key.
        case requestID = "request_id"
    }

    /// Creates terms from their values.
    ///
    /// - Parameters:
    ///   - source: The absolute path of the stopped source bundle.
    ///   - timeToLive: The time to live in seconds.
    ///   - priority: The queue priority, where higher values go first.
    ///   - restartPolicy: When the daemon boots the VM again.
    ///   - sharedDirectory: The absolute path of a host directory to share, or `nil`.
    ///   - sharedDirectoryIsReadOnly: Whether the guest can only read the shared directory.
    ///   - bootTimeout: The longest wait for each boot, in seconds.
    ///   - detached: Whether the lease outlives the client's connection once it is ready.
    ///   - requestID: The identifier that names the request when the client sends it again.
    public init(
        source: String,
        timeToLive: Int,
        priority: Int = 0,
        restartPolicy: RestartPolicy = .onFailure,
        sharedDirectory: String? = nil,
        sharedDirectoryIsReadOnly: Bool = false,
        bootTimeout: Int = 900,
        detached: Bool = false,
        requestID: UUID? = nil,
    ) {
        self.source = source
        self.timeToLive = timeToLive
        self.priority = priority
        self.restartPolicy = restartPolicy
        self.sharedDirectory = sharedDirectory
        self.sharedDirectoryIsReadOnly = sharedDirectoryIsReadOnly
        self.bootTimeout = bootTimeout
        self.detached = detached
        self.requestID = requestID
    }

    /// Decodes terms and reads the shared directory from whichever of its two keys is present.
    ///
    /// - Parameter decoder: The decoder to read from.
    /// - Throws: `DecodingError` when a value is missing or malformed, or when both shared
    ///   directory keys are present.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        source = try container.decode(String.self, forKey: .source)
        timeToLive = try container.decode(Int.self, forKey: .timeToLive)
        priority = try container.decode(Int.self, forKey: .priority)
        restartPolicy = try container.decode(RestartPolicy.self, forKey: .restartPolicy)
        bootTimeout = try container.decode(Int.self, forKey: .bootTimeout)
        detached = try container.decode(Bool.self, forKey: .detached)
        requestID = try container.decodeIfPresent(UUID.self, forKey: .requestID)
        let writable = try container.decodeIfPresent(String.self, forKey: .sharedDirectory)
        let readOnly = try container.decodeIfPresent(String.self, forKey: .readOnlySharedDirectory)
        guard writable == nil || readOnly == nil else {
            throw DecodingError.dataCorruptedError(
                forKey: .readOnlySharedDirectory,
                in: container,
                debugDescription: "The terms name both a writable and a read-only shared directory.",
            )
        }
        sharedDirectory = readOnly ?? writable
        sharedDirectoryIsReadOnly = readOnly != nil
    }

    /// Encodes the terms with the shared directory under the key for its access.
    ///
    /// - Parameter encoder: The encoder to write to.
    /// - Throws: `EncodingError` when the encoder rejects a value.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(source, forKey: .source)
        try container.encode(timeToLive, forKey: .timeToLive)
        try container.encode(priority, forKey: .priority)
        try container.encode(restartPolicy, forKey: .restartPolicy)
        try container.encode(bootTimeout, forKey: .bootTimeout)
        try container.encode(detached, forKey: .detached)
        try container.encodeIfPresent(requestID, forKey: .requestID)
        try container.encodeIfPresent(
            sharedDirectory,
            forKey: sharedDirectoryIsReadOnly ? .readOnlySharedDirectory : .sharedDirectory,
        )
    }

    /// Checks the ranges of the terms with the source as a path.
    ///
    /// - Throws: ``PoolError/invalidRequest(reason:)`` when a path is not absolute, the shared
    ///   directory is read-only without a path, or a duration is out of range.
    public func validate() throws(PoolError) {
        guard source.hasPrefix("/") else {
            throw .invalidRequest(reason: "the source \(source) is not an absolute path")
        }
        guard sharedDirectory != nil || !sharedDirectoryIsReadOnly else {
            throw .invalidRequest(reason: "a read-only share needs a shared directory")
        }
        if let sharedDirectory, !sharedDirectory.hasPrefix("/") {
            throw .invalidRequest(reason: "the shared directory \(sharedDirectory) is not an absolute path")
        }
        guard (1 ... Self.maximumTimeToLive).contains(timeToLive) else {
            throw .invalidRequest(reason: "the time to live takes 1 to \(Self.maximumTimeToLive) seconds")
        }
        guard (1 ... Self.maximumBootTimeout).contains(bootTimeout) else {
            throw .invalidRequest(reason: "the boot timeout takes 1 to \(Self.maximumBootTimeout) seconds")
        }
    }
}

/// The stage of a lease that holds a slot.
public enum LeasePhase: String, Codable, Sendable {
    /// The daemon clones the source and boots the VM.
    case starting

    /// The VM answers on SSH with its own credentials.
    case ready

    /// The VM stopped and waits for its next boot under the restart policy.
    case restarting

    /// The lease ended and the daemon stops the VM and deletes the clone.
    case stopping
}

/// A lease as clients see it.
///
/// A summary for a paired client names no host path. It names the source by the name that the
/// client sent, and it has no clone and no guest address.
public struct LeaseSummary: Codable, Sendable, Equatable {
    /// The lease's identifier.
    public var id: LeaseID

    /// The source bundle's path, or the source's name in a summary for a paired client.
    public var source: String

    /// The clone's bundle path, or `nil` in a summary for a paired client.
    ///
    /// `Scripts/ssh.sh` and `macpool ip` accept the path.
    public var bundle: String?

    /// The lease's stage.
    public var phase: LeasePhase

    /// The guest's IPv4 address while the VM is ready, otherwise `nil`.
    ///
    /// A summary for a paired client has no address.
    public var address: String?

    /// The time at which the lease expires, or `nil` before the VM is first ready.
    public var expiresAt: Date?

    /// The number of times the daemon booted the VM again.
    public var restarts: Int

    /// Whether the lease outlives its client's connection.
    public var detached: Bool

    /// The queue priority from the request.
    public var priority: Int

    /// The JSON keys of the summary.
    private enum CodingKeys: String, CodingKey {
        /// The `id` key.
        case id
        /// The `source` key.
        case source
        /// The `bundle` key.
        case bundle
        /// The `phase` key.
        case phase
        /// The `address` key.
        case address
        /// The `expires_at` key.
        case expiresAt = "expires_at"
        /// The `restarts` key.
        case restarts
        /// The `detached` key.
        case detached
        /// The `priority` key.
        case priority
    }
}

/// A request that waits for a slot, as clients see it.
public struct QueuedSummary: Codable, Sendable, Equatable {
    /// The request's place in the queue, starting at 1.
    public var position: Int

    /// The source bundle's path, or the source's name in a summary for a paired client.
    public var source: String

    /// The request's priority.
    public var priority: Int

    /// The time at which the request joined the queue.
    public var since: Date
}

/// An image in the data directory, as clients see it.
public struct ImageSummary: Codable, Sendable, Equatable {
    /// The image's directory name.
    public var name: String

    /// The image's bundle path. Pass it to `lease --from`.
    public var path: String

    /// Whether the daemon leases clones of the image.
    public var isReady: Bool

    /// The build of each piece of software in the image, keyed by a name such as `xcode`.
    public var builds: [String: String]

    /// Why the image record cannot be read, or `nil` if it can.
    public var problem: String?

    /// Creates a summary.
    ///
    /// - Parameters:
    ///   - name: The image's directory name.
    ///   - path: The image's bundle path.
    ///   - isReady: Whether the daemon leases clones of the image.
    ///   - builds: The build of each piece of software in the image.
    ///   - problem: Why the image record cannot be read.
    public init(name: String, path: String, isReady: Bool, builds: [String: String] = [:], problem: String? = nil) {
        self.name = name
        self.path = path
        self.isReady = isReady
        self.builds = builds
        self.problem = problem
    }

    /// The JSON keys of the summary.
    private enum CodingKeys: String, CodingKey {
        /// The `name` key.
        case name
        /// The `path` key.
        case path
        /// The `ready` key.
        case isReady = "ready"
        /// The `builds` key.
        case builds
        /// The `problem` key.
        case problem
    }
}

/// The pool's slots, leases, queue, and images, as clients see them.
public struct PoolSummary: Codable, Sendable, Equatable {
    /// The number of VMs that the daemon runs at once.
    public var slots: Int

    /// The leases that hold a slot, ordered by identifier.
    public var leases: [LeaseSummary]

    /// The requests that wait for a slot, in the order they will get one.
    public var queue: [QueuedSummary]

    /// The images in the data directory, ordered by name.
    ///
    /// Only clients on this Mac receive images. A paired Mac receives an empty array.
    public var images: [ImageSummary]

    /// The state of the listener for paired Macs at the first address, or `nil` when the daemon
    /// serves only its local socket.
    ///
    /// Only clients on this Mac receive it.
    public var listener: ListenerSummary?

    /// The states of the listeners for the other addresses, in the order of the daemon's
    /// settings.
    ///
    /// Only clients on this Mac receive them.
    public var otherListeners: [ListenerSummary]

    /// The hosts that report to this daemon as their coordinator, ordered by name and key.
    public var hosts: [HostSummary]

    /// Creates a summary.
    ///
    /// - Parameters:
    ///   - slots: The number of VMs that the daemon runs at once.
    ///   - leases: The leases that hold a slot.
    ///   - queue: The requests that wait for a slot.
    ///   - images: The images in the data directory.
    ///   - listener: The state of the listener for paired Macs at the first address, or `nil`.
    ///   - otherListeners: The states of the listeners for the other addresses.
    ///   - hosts: The hosts that report to this daemon.
    public init(
        slots: Int,
        leases: [LeaseSummary],
        queue: [QueuedSummary],
        images: [ImageSummary] = [],
        listener: ListenerSummary? = nil,
        otherListeners: [ListenerSummary] = [],
        hosts: [HostSummary] = [],
    ) {
        self.slots = slots
        self.leases = leases
        self.queue = queue
        self.images = images
        self.listener = listener
        self.otherListeners = otherListeners
        self.hosts = hosts
    }

    /// Decodes a summary and treats a missing `images` key as no images.
    ///
    /// A daemon from before images existed sends no such key, and one from before listeners
    /// existed sends no `listener` key. A missing `other_listeners` key means one listener at
    /// most, and a missing `hosts` key means that no host reports.
    ///
    /// - Parameter decoder: The decoder.
    /// - Throws: `DecodingError` when a key is missing or holds a value of the wrong type.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        slots = try container.decode(Int.self, forKey: .slots)
        leases = try container.decode([LeaseSummary].self, forKey: .leases)
        queue = try container.decode([QueuedSummary].self, forKey: .queue)
        images = try container.decodeIfPresent([ImageSummary].self, forKey: .images) ?? []
        listener = try container.decodeIfPresent(ListenerSummary.self, forKey: .listener)
        otherListeners = try container.decodeIfPresent([ListenerSummary].self, forKey: .otherListeners) ?? []
        hosts = try container.decodeIfPresent([HostSummary].self, forKey: .hosts) ?? []
    }

    /// Encodes the summary and leaves out `other_listeners` when the daemon has one listener at
    /// most.
    ///
    /// A paired Mac therefore receives no key about listeners.
    ///
    /// - Parameter encoder: The encoder to write to.
    /// - Throws: `EncodingError` when the encoder rejects a value.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(slots, forKey: .slots)
        try container.encode(leases, forKey: .leases)
        try container.encode(queue, forKey: .queue)
        try container.encode(images, forKey: .images)
        try container.encodeIfPresent(listener, forKey: .listener)
        if !otherListeners.isEmpty {
            try container.encode(otherListeners, forKey: .otherListeners)
        }
        try container.encode(hosts, forKey: .hosts)
    }

    /// The JSON keys of the summary.
    private enum CodingKeys: String, CodingKey {
        /// The `slots` key.
        case slots
        /// The `leases` key.
        case leases
        /// The `queue` key.
        case queue
        /// The `images` key.
        case images
        /// The `listener` key.
        case listener
        /// The `other_listeners` key.
        case otherListeners = "other_listeners"
        /// The `hosts` key.
        case hosts
    }
}

/// The state of the daemon's listener for paired Macs.
public struct ListenerSummary: Codable, Sendable, Equatable {
    /// The address that the listener binds to.
    public var address: String

    /// The port of the listener, or the port that the daemon tries while the listener is not up.
    ///
    /// While the daemon does not listen on a port that the system picks, the port is 0.
    public var port: UInt16

    /// Why the daemon does not listen, or `nil` while it listens.
    ///
    /// The daemon tries again after ``PeerSettings/retryInterval``.
    public var problem: String?

    /// The ranges of addresses that may connect in CIDR notation, such as `192.0.2.0/24`, or an
    /// empty array when every address may connect.
    ///
    /// The ranges follow the order of ``PeerSettings/allowedSources``.
    public var allowedSources: [String]

    /// Creates a summary of the listener.
    ///
    /// - Parameters:
    ///   - address: The address that the listener binds to.
    ///   - port: The port of the listener, or the port that the daemon tries.
    ///   - problem: Why the daemon does not listen, or `nil` while it listens.
    ///   - allowedSources: The ranges of addresses that may connect, or an empty array for every
    ///     address.
    public init(address: String, port: UInt16, problem: String?, allowedSources: [String] = []) {
        self.address = address
        self.port = port
        self.problem = problem
        self.allowedSources = allowedSources
    }

    /// Decodes a summary and treats a missing `allowed_sources` key as every address.
    ///
    /// A daemon from before the ranges existed sends no such key.
    ///
    /// - Parameter decoder: The decoder.
    /// - Throws: `DecodingError` when a key is missing or holds a value of the wrong type.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        address = try container.decode(String.self, forKey: .address)
        port = try container.decode(UInt16.self, forKey: .port)
        problem = try container.decodeIfPresent(String.self, forKey: .problem)
        allowedSources = try container.decodeIfPresent([String].self, forKey: .allowedSources) ?? []
    }

    /// The JSON keys of the summary.
    private enum CodingKeys: String, CodingKey {
        /// The `address` key.
        case address
        /// The `port` key.
        case port
        /// The `problem` key.
        case problem
        /// The `allowed_sources` key.
        case allowedSources = "allowed_sources"
    }
}

/// A request from a client to the daemon.
///
/// Each request is one JSON object on its own line, with the kind under the `request` key.
public enum PoolRequest: Sendable, Equatable, Codable {
    /// Asks for a lease. The daemon answers with progress replies on the same connection until
    /// the lease ends or the client disconnects.
    ///
    /// - Parameter terms: The lease's terms.
    case lease(LeaseTerms)

    /// Attaches the connection to an existing lease, for example after the daemon restarted.
    ///
    /// - Parameter id: The lease's identifier.
    case attach(LeaseID)

    /// Ends a lease.
    ///
    /// - Parameter id: The lease's identifier.
    case release(LeaseID)

    /// Moves a lease's expiry to its time to live after now.
    ///
    /// - Parameter id: The lease's identifier.
    case renew(LeaseID)

    /// Asks for the pool's state.
    case status

    /// Opens an invitation for one client Mac to pair with this host.
    ///
    /// Only the local user may invite. The daemon replies with
    /// ``PoolReply/invitation(_:expiresAt:)`` and keeps the invitation open while the connection
    /// stays open. When a client pairs, the daemon sends ``PoolReply/paired(_:)`` on the same
    /// connection. A newer invitation replaces this one.
    ///
    /// The client that pairs with the code may ask for priorities up to `priorityCeiling`. A Mac
    /// that is already paired keeps its own ceiling.
    ///
    /// If `mayHost` is set, the Mac that pairs may also send ``report(_:)``, and this daemon then
    /// acts as its coordinator. A Mac that is already paired gains this right from such a code.
    ///
    /// - Parameters:
    ///   - address: The host's address that the code carries to clients, such as
    ///     `example.local`, or `nil` for the address that the daemon listens on.
    ///   - priorityCeiling: The highest priority that the client may ask for, 0 or more.
    ///   - mayHost: Whether the Mac that pairs may report to this daemon as a host.
    case invite(address: String? = nil, priorityCeiling: Int = 0, mayHost: Bool = false)

    /// Pairs the sending Mac with the host.
    ///
    /// A Mac that the host does not know may send only this request, once per connection. A paired
    /// Mac may send it with a new code to restore its record of the host. The host then leaves its
    /// record of the Mac unchanged.
    ///
    /// - Parameters:
    ///   - secret: The secret of the pairing code in base32.
    ///   - name: The name that the host shows to people for the sending Mac.
    case pair(secret: String, name: String)

    /// Blocks a paired Mac and closes its connections.
    ///
    /// Only the local user may revoke a Mac. The daemon marks the Mac's record as blocked and
    /// keeps the record's other fields. It then closes every connection of the Mac. The Mac's
    /// waiting requests leave the queue, and its attached leases end. Its detached leases run
    /// until they expire unless `endLeases` is set. The daemon replies with
    /// ``PoolReply/revoked(_:connections:leases:)``.
    ///
    /// If the daemon cannot save the block, or if the list has no record of the key, it still
    /// closes the connections and ends the same leases. The reply is then a failure that says so.
    /// If a save fails but the list that the daemon reads again holds the block, the reply is
    /// ``PoolReply/revoked(_:connections:leases:)``.
    ///
    /// - Parameters:
    ///   - key: The Mac's ``KeyFingerprint/shortKey`` or its full fingerprint. The daemon takes no
    ///     name, because each Mac chooses its own name and two Macs may choose the same one.
    ///   - endLeases: Whether the daemon also ends the Mac's detached leases.
    case revoke(key: String, endLeases: Bool = false)

    /// Lets a revoked Mac connect again.
    ///
    /// Only the local user may unblock a Mac. The daemon clears the block of the Mac's record and
    /// keeps the record's other fields, so the Mac keeps its name and priority ceiling. It also
    /// drops a block that it keeps only in memory. The Mac then connects with its key as before and
    /// needs no new pairing code. The daemon replies with ``PoolReply/unblocked(_:)``, also for a
    /// Mac that was not blocked.
    ///
    /// If the save of the list fails, the daemon reads the list again. When the record there is
    /// not blocked, the request succeeds. Otherwise it fails, and the Mac stays blocked.
    ///
    /// - Parameter key: The Mac's ``KeyFingerprint/shortKey`` or its full fingerprint.
    case unblock(key: String)

    /// Asks the host to forget the sending Mac.
    ///
    /// Only a paired Mac may send this request. If the Mac has leases and `endLeases` is not set,
    /// the daemon refuses the request. Otherwise it removes the Mac's record, ends the leases,
    /// replies with ``PoolReply/forgotten(leases:)``, and closes every connection of the Mac. The
    /// Mac can then return only with a new pairing code.
    ///
    /// If the daemon cannot read its list of paired Macs, it refuses the request and changes
    /// nothing. The same holds when a save fails and the list still names the Mac. If a save
    /// fails after the rename that removed the Mac's record, the daemon forgets the Mac.
    ///
    /// - Parameter endLeases: Whether the daemon ends the Mac's leases.
    case forget(endLeases: Bool = false)

    /// Turns the connection into a byte stream to the SSH server of a ready lease's guest.
    ///
    /// The daemon connects to port 22 of the guest and replies with ``PoolReply/ready(_:)``. After
    /// that line the connection carries the bytes between the client and the guest's SSH server
    /// in both directions. If the guest refuses the connection, the reply is a failure and the
    /// connection closes.
    ///
    /// The daemon refuses the request when the lease is not ready, when the connection waits for
    /// or holds a lease, and when a paired Mac already has 8 streams. It keeps serving the
    /// connection after such a refusal. A stream ends when its lease stops being ready, when the
    /// host revokes the Mac or no longer accepts it, or when the daemon stops. Ending the stream
    /// leaves the lease as it is.
    ///
    /// Send the request on a connection that sends no heartbeats, and send nothing after it until
    /// the reply arrives. The daemon passes every byte after the request to the guest.
    ///
    /// - Parameter id: The lease's identifier.
    case connect(LeaseID)

    /// Asks for the account and the pinned host keys that log in to a ready lease's guest.
    ///
    /// The daemon replies with ``PoolReply/access(_:)`` and connects to no guest. It refuses the
    /// request when the lease is not ready and when the lease pins no host key. It also refuses it
    /// when it cannot read the guest's account or the account breaks the rules of ``GuestAccess``.
    /// Only the lease's owner receives the access, and no other reply carries the password.
    ///
    /// - Parameter id: The lease's identifier.
    case access(LeaseID)

    /// Tells the daemon that a paired Mac still runs.
    ///
    /// The daemon sends no reply. It closes the connection of a paired Mac that sent no request
    /// for 60 seconds. A Mac that holds a connection open therefore sends this request at least
    /// every ``PoolClient/heartbeatInterval``.
    case heartbeat

    /// Tells the coordinator the sending host's state.
    ///
    /// Only a paired Mac whose record allows it may report. See ``TrustedClient/mayHost``. The
    /// coordinator sends no reply to a report it accepts. The latest report of each host replaces
    /// the earlier one and appears in ``PoolSummary/hosts`` until the host's connection closes.
    ///
    /// - Parameter report: The host's state.
    case report(HostReport)

    /// Tells the coordinator that this host accepted a lease that the coordinator placed on it.
    ///
    /// The host sends it in answer to ``PoolReply/grant(_:)``. See ``HostGrant``.
    ///
    /// - Parameter ticket: The ticket of the grant.
    case granted(ticket: UInt64)

    /// Tells the coordinator that this host refused a lease that the coordinator placed on it.
    ///
    /// - Parameters:
    ///   - ticket: The ticket of the grant.
    ///   - reason: Why the host refused.
    case declined(ticket: UInt64, reason: String)

    /// The JSON keys of a request.
    private enum CodingKeys: String, CodingKey {
        /// The kind of request.
        case request
        /// The terms of a lease request.
        case terms
        /// The lease of an attach, release, renew, connect, or access request.
        case lease
        /// The address of an invitation.
        case address
        /// The priority ceiling of an invitation.
        case priorityCeiling = "priority_ceiling"
        /// Whether the Mac that pairs with an invitation may report as a host.
        case mayHost = "may_host"
        /// The report of a host.
        case report
        /// The ticket of a grant.
        case ticket
        /// Why a host refused a grant.
        case reason
        /// The secret of a pairing.
        case secret
        /// The name of a pairing Mac.
        case name
        /// The key of a Mac to revoke or unblock.
        case key
        /// Whether a revocation or a request to forget ends leases.
        case endLeases = "end_leases"
    }

    /// Decodes a request.
    ///
    /// - Parameter decoder: The decoder to read from.
    /// - Throws: `DecodingError` when the kind is unknown or a field is missing.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .request)
        switch kind {
        case "lease":
            self = try .lease(container.decode(LeaseTerms.self, forKey: .terms))
        case "attach":
            self = try .attach(container.decode(LeaseID.self, forKey: .lease))
        case "release":
            self = try .release(container.decode(LeaseID.self, forKey: .lease))
        case "renew":
            self = try .renew(container.decode(LeaseID.self, forKey: .lease))
        case "status":
            self = .status
        case "invite":
            self = try .invite(
                address: container.decodeIfPresent(String.self, forKey: .address),
                priorityCeiling: container.decodeIfPresent(Int.self, forKey: .priorityCeiling) ?? 0,
                mayHost: container.decodeIfPresent(Bool.self, forKey: .mayHost) ?? false,
            )
        case "pair":
            self = try .pair(
                secret: container.decode(String.self, forKey: .secret),
                name: container.decode(String.self, forKey: .name),
            )
        case "revoke":
            self = try .revoke(
                key: container.decode(String.self, forKey: .key),
                endLeases: container.decodeIfPresent(Bool.self, forKey: .endLeases) ?? false,
            )
        case "unblock":
            self = try .unblock(key: container.decode(String.self, forKey: .key))
        case "forget":
            self = try .forget(endLeases: container.decodeIfPresent(Bool.self, forKey: .endLeases) ?? false)
        case "connect":
            self = try .connect(container.decode(LeaseID.self, forKey: .lease))
        case "access":
            self = try .access(container.decode(LeaseID.self, forKey: .lease))
        case "heartbeat":
            self = .heartbeat
        case "report":
            self = try .report(container.decode(HostReport.self, forKey: .report))
        case "granted":
            self = try .granted(ticket: container.decode(UInt64.self, forKey: .ticket))
        case "declined":
            self = try .declined(
                ticket: container.decode(UInt64.self, forKey: .ticket),
                reason: container.decode(String.self, forKey: .reason),
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .request,
                in: container,
                debugDescription: "unknown request \(kind)",
            )
        }
    }

    /// Encodes the request.
    ///
    /// - Parameter encoder: The encoder to write to.
    /// - Throws: An error when the encoder rejects a value.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .lease(terms):
            try container.encode("lease", forKey: .request)
            try container.encode(terms, forKey: .terms)
        case let .attach(id):
            try container.encode("attach", forKey: .request)
            try container.encode(id, forKey: .lease)
        case let .release(id):
            try container.encode("release", forKey: .request)
            try container.encode(id, forKey: .lease)
        case let .renew(id):
            try container.encode("renew", forKey: .request)
            try container.encode(id, forKey: .lease)
        case .status:
            try container.encode("status", forKey: .request)
        case let .invite(address, priorityCeiling, mayHost):
            try container.encode("invite", forKey: .request)
            try container.encodeIfPresent(address, forKey: .address)
            try container.encode(priorityCeiling, forKey: .priorityCeiling)
            try container.encode(mayHost, forKey: .mayHost)
        case let .pair(secret, name):
            try container.encode("pair", forKey: .request)
            try container.encode(secret, forKey: .secret)
            try container.encode(name, forKey: .name)
        case let .revoke(key, endLeases):
            try container.encode("revoke", forKey: .request)
            try container.encode(key, forKey: .key)
            try container.encode(endLeases, forKey: .endLeases)
        case let .unblock(key):
            try container.encode("unblock", forKey: .request)
            try container.encode(key, forKey: .key)
        case let .forget(endLeases):
            try container.encode("forget", forKey: .request)
            try container.encode(endLeases, forKey: .endLeases)
        case let .connect(id):
            try container.encode("connect", forKey: .request)
            try container.encode(id, forKey: .lease)
        case let .access(id):
            try container.encode("access", forKey: .request)
            try container.encode(id, forKey: .lease)
        case .heartbeat:
            try container.encode("heartbeat", forKey: .request)
        case let .report(report):
            try container.encode("report", forKey: .request)
            try container.encode(report, forKey: .report)
        case let .granted(ticket):
            try container.encode("granted", forKey: .request)
            try container.encode(ticket, forKey: .ticket)
        case let .declined(ticket, reason):
            try container.encode("declined", forKey: .request)
            try container.encode(ticket, forKey: .ticket)
            try container.encode(reason, forKey: .reason)
        }
    }
}

/// What the daemon on the other end of a connection between Macs is.
enum PeerRole: String, Codable, Sendable {
    /// A daemon that leases its VMs to paired Macs.
    case host
}

/// The line that a host sends first on a connection from another Mac, before any request.
///
/// A client in TLS 1.3 finishes its handshake before the host checks the client's key, so a
/// refused client also sees a ready connection. The greeting tells the client that the host
/// admitted it. The line has the form of a reply of the kind `hello`. ``PoolReply`` does not
/// decode this kind.
struct HostGreeting: Codable, Sendable, Equatable {
    /// The version of the application protocol that ALPN chose.
    var version: Int

    /// What the daemon is.
    var role: PeerRole

    /// The JSON keys of a greeting.
    private enum CodingKeys: String, CodingKey {
        /// The kind of message. A greeting always has `hello`.
        case reply
        /// The protocol version.
        case version
        /// The daemon's role.
        case role
    }

    /// The kind of message under the `reply` key.
    private static let kind = "hello"

    /// Creates a greeting.
    ///
    /// - Parameters:
    ///   - version: The protocol version.
    ///   - role: What the daemon is.
    init(version: Int, role: PeerRole) {
        self.version = version
        self.role = role
    }

    /// Decodes a greeting.
    ///
    /// - Parameter decoder: The decoder to read from.
    /// - Throws: `DecodingError` when the line is another kind of message or a field is missing.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .reply)
        guard kind == Self.kind else {
            throw DecodingError.dataCorruptedError(
                forKey: .reply,
                in: container,
                debugDescription: "expected a greeting, not \(kind)",
            )
        }
        version = try container.decode(Int.self, forKey: .version)
        role = try container.decode(PeerRole.self, forKey: .role)
    }

    /// Encodes the greeting.
    ///
    /// - Parameter encoder: The encoder to write to.
    /// - Throws: An error when the encoder rejects a value.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.kind, forKey: .reply)
        try container.encode(version, forKey: .version)
        try container.encode(role, forKey: .role)
    }
}

/// The first line that a client receives from a host.
///
/// If the host admits the client, it sends a ``HostGreeting``. If it refuses the connection after
/// the handshake, it sends a failure reply with the reason and closes the connection.
enum HostOpening: Decodable, Sendable, Equatable {
    /// The host admitted the client.
    ///
    /// - Parameter greeting: The host's greeting.
    case greeting(HostGreeting)

    /// The host refused the connection.
    ///
    /// - Parameter reason: The host's description of the refusal.
    case refusal(String)

    /// The JSON keys that tell a refusal from a greeting.
    private enum CodingKeys: String, CodingKey {
        /// The kind of message.
        case reply
        /// The reason of a refusal.
        case reason
    }

    /// Decodes a greeting or a refusal.
    ///
    /// - Parameter decoder: The decoder to read from.
    /// - Throws: `DecodingError` when the line is neither a greeting nor a failure reply.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if try container.decode(String.self, forKey: .reply) == "failure" {
            self = try .refusal(container.decode(String.self, forKey: .reason))
        } else {
            self = try .greeting(HostGreeting(from: decoder))
        }
    }
}

/// A reply from the daemon to a client.
///
/// Each reply is one JSON object on its own line, with the kind under the `reply` key.
public enum PoolReply: Sendable, Equatable, Codable {
    /// The lease request waits for a slot.
    ///
    /// - Parameter position: The request's place in the queue, starting at 1.
    case queued(position: Int)

    /// The lease holds a slot and its VM boots.
    ///
    /// - Parameter lease: The lease.
    case starting(LeaseSummary)

    /// The lease's VM is ready.
    ///
    /// - Parameter lease: The lease, with the guest's address.
    case ready(LeaseSummary)

    /// The account and the pinned host keys that log in to a lease's guest.
    ///
    /// The daemon sends it only in reply to ``PoolRequest/access(_:)``.
    ///
    /// - Parameter guest: The access.
    case access(GuestAccess)

    /// The lease's VM stopped and boots again under the restart policy.
    ///
    /// - Parameters:
    ///   - lease: The lease.
    ///   - reason: Why the VM stopped.
    case restarting(LeaseSummary, reason: String)

    /// The lease ended and its VM is stopped or stopping.
    ///
    /// - Parameters:
    ///   - id: The lease's identifier.
    ///   - reason: Why the lease ended.
    case ended(LeaseID, reason: String)

    /// The lease's expiry moved.
    ///
    /// The daemon sends this reply to the client that renewed the lease. It also sends it to the
    /// client attached to the lease if that is another client.
    ///
    /// - Parameter lease: The lease with its new expiry.
    case renewed(LeaseSummary)

    /// The daemon accepted a release.
    ///
    /// - Parameter id: The released lease's identifier.
    case released(LeaseID)

    /// The pool's state.
    ///
    /// - Parameter pool: The slots, leases, and queue.
    case status(PoolSummary)

    /// The daemon rejected the request.
    ///
    /// - Parameter message: Why the request failed.
    case failure(String)

    /// The code of a new invitation.
    ///
    /// - Parameters:
    ///   - code: The code that a client Mac pairs with.
    ///   - expiresAt: When the invitation ends unless a client paired.
    case invitation(PairingCode, expiresAt: Date)

    /// A pairing finished.
    ///
    /// The inviting connection receives the client Mac, and the client receives the host.
    ///
    /// - Parameter mac: The Mac on the other side of the pairing.
    case paired(PairedMac)

    /// A Mac that the host already trusts used the code of the invitation.
    ///
    /// Only the inviting connection receives this reply, and the invitation ends. The host left
    /// its record of the Mac unchanged. The Mac receives ``paired(_:)`` with the host.
    ///
    /// - Parameter mac: The paired Mac with the name in the host's record.
    case alreadyPaired(PairedMac)

    /// A Mac sent a wrong secret for the open invitation.
    ///
    /// Only the inviting connection receives this reply, once per invitation. The invitation stays
    /// open. A secret has 128 random bits. A wrong one therefore means that the sender does not
    /// have the code.
    case wrongCode

    /// The host revoked a paired Mac.
    ///
    /// - Parameters:
    ///   - mac: The Mac with the name in the host's record.
    ///   - connections: The number of the Mac's connections that the daemon closed.
    ///   - leases: The number of the Mac's leases that the revocation ended.
    case revoked(PairedMac, connections: Int, leases: Int)

    /// The host lets a paired Mac connect again.
    ///
    /// - Parameter mac: The Mac with the name in the host's record.
    case unblocked(PairedMac)

    /// The host forgot the sending Mac and closes its connections.
    ///
    /// - Parameter leases: The number of the Mac's leases that the request ended.
    case forgotten(leases: Int)

    /// Places a lease on the receiving host, from its coordinator.
    ///
    /// The coordinator sends it on the connection on which the host reports. The host answers
    /// with ``PoolRequest/granted(ticket:)`` or ``PoolRequest/declined(ticket:reason:)``.
    ///
    /// - Parameter grant: The lease's client, source, and priority.
    case grant(HostGrant)

    /// Sends the client of a coordinator to the host that accepted its lease.
    ///
    /// The coordinator sends it in answer to ``PoolRequest/lease(_:)`` after the host accepted the
    /// coordinator's grant. The client then connects to the host and sends the same lease request
    /// there within 60 seconds.
    ///
    /// - Parameter host: The host's name, key, and listener.
    case placed(PlacedHost)

    /// The JSON keys of a reply.
    private enum CodingKeys: String, CodingKey {
        /// The kind of reply.
        case reply
        /// The queue position.
        case position
        /// The lease summary.
        case lease
        /// The lease identifier.
        case id
        /// The reason or failure message.
        case reason
        /// The pool summary.
        case pool
        /// The pairing code.
        case code
        /// The end of an invitation.
        case expiresAt = "expires_at"
        /// The Mac on the other side of a pairing, or the revoked or unblocked Mac.
        case mac
        /// The number of connections that a revocation closed.
        case connections
        /// The number of leases that a revocation or a request to forget ended.
        case leases
        /// The access to a lease's guest.
        case guest
        /// A lease that the coordinator places on a host.
        case grant
        /// The host that accepted a lease of the coordinator.
        case host
    }

    /// Decodes a reply.
    ///
    /// - Parameter decoder: The decoder to read from.
    /// - Throws: `DecodingError` when the kind is unknown or a field is missing.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .reply)
        switch kind {
        case "queued":
            self = try .queued(position: container.decode(Int.self, forKey: .position))
        case "starting":
            self = try .starting(container.decode(LeaseSummary.self, forKey: .lease))
        case "ready":
            self = try .ready(container.decode(LeaseSummary.self, forKey: .lease))
        case "access":
            self = try .access(container.decode(GuestAccess.self, forKey: .guest))
        case "restarting":
            self = try .restarting(
                container.decode(LeaseSummary.self, forKey: .lease),
                reason: container.decode(String.self, forKey: .reason),
            )
        case "ended":
            self = try .ended(
                container.decode(LeaseID.self, forKey: .id),
                reason: container.decode(String.self, forKey: .reason),
            )
        case "renewed":
            self = try .renewed(container.decode(LeaseSummary.self, forKey: .lease))
        case "released":
            self = try .released(container.decode(LeaseID.self, forKey: .id))
        case "status":
            self = try .status(container.decode(PoolSummary.self, forKey: .pool))
        case "failure":
            self = try .failure(container.decode(String.self, forKey: .reason))
        case "invitation":
            self = try .invitation(
                container.decode(PairingCode.self, forKey: .code),
                expiresAt: container.decode(Date.self, forKey: .expiresAt),
            )
        case "paired":
            self = try .paired(container.decode(PairedMac.self, forKey: .mac))
        case "already_paired":
            self = try .alreadyPaired(container.decode(PairedMac.self, forKey: .mac))
        case "wrong_code":
            self = .wrongCode
        case "revoked":
            self = try .revoked(
                container.decode(PairedMac.self, forKey: .mac),
                connections: container.decode(Int.self, forKey: .connections),
                leases: container.decode(Int.self, forKey: .leases),
            )
        case "unblocked":
            self = try .unblocked(container.decode(PairedMac.self, forKey: .mac))
        case "forgotten":
            self = try .forgotten(leases: container.decode(Int.self, forKey: .leases))
        case "grant":
            self = try .grant(container.decode(HostGrant.self, forKey: .grant))
        case "placed":
            self = try .placed(container.decode(PlacedHost.self, forKey: .host))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .reply,
                in: container,
                debugDescription: "unknown reply \(kind)",
            )
        }
    }

    /// The kind of reply under the `reply` key, such as `ready` or `already_paired`.
    var kind: String {
        switch self {
        case .queued: "queued"
        case .starting: "starting"
        case .ready: "ready"
        case .access: "access"
        case .restarting: "restarting"
        case .ended: "ended"
        case .renewed: "renewed"
        case .released: "released"
        case .status: "status"
        case .failure: "failure"
        case .invitation: "invitation"
        case .paired: "paired"
        case .alreadyPaired: "already_paired"
        case .wrongCode: "wrong_code"
        case .revoked: "revoked"
        case .unblocked: "unblocked"
        case .forgotten: "forgotten"
        case .grant: "grant"
        case .placed: "placed"
        }
    }

    /// Encodes the reply.
    ///
    /// - Parameter encoder: The encoder to write to.
    /// - Throws: An error when the encoder rejects a value.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .reply)
        switch self {
        case let .queued(position):
            try container.encode(position, forKey: .position)
        case let .starting(lease), let .ready(lease), let .renewed(lease):
            try container.encode(lease, forKey: .lease)
        case let .access(guest):
            try container.encode(guest, forKey: .guest)
        case let .restarting(lease, reason):
            try container.encode(lease, forKey: .lease)
            try container.encode(reason, forKey: .reason)
        case let .ended(id, reason):
            try container.encode(id, forKey: .id)
            try container.encode(reason, forKey: .reason)
        case let .released(id):
            try container.encode(id, forKey: .id)
        case let .status(pool):
            try container.encode(pool, forKey: .pool)
        case let .failure(message):
            try container.encode(message, forKey: .reason)
        case let .invitation(code, expiresAt):
            try container.encode(code, forKey: .code)
            try container.encode(expiresAt, forKey: .expiresAt)
        case let .paired(mac), let .alreadyPaired(mac), let .unblocked(mac):
            try container.encode(mac, forKey: .mac)
        case .wrongCode:
            break
        case let .revoked(mac, connections, leases):
            try container.encode(mac, forKey: .mac)
            try container.encode(connections, forKey: .connections)
            try container.encode(leases, forKey: .leases)
        case let .forgotten(leases):
            try container.encode(leases, forKey: .leases)
        case let .grant(grant):
            try container.encode(grant, forKey: .grant)
        case let .placed(host):
            try container.encode(host, forKey: .host)
        }
    }
}

/// The Mac on the other side of a pairing.
public struct PairedMac: Sendable, Equatable, Codable {
    /// The name that the Mac gave for itself.
    public var name: String

    /// The fingerprint of the Mac's key.
    public var key: KeyFingerprint

    /// Creates a description of a paired Mac.
    ///
    /// - Parameters:
    ///   - name: The name that the Mac gave for itself.
    ///   - key: The fingerprint of its key.
    public init(name: String, key: KeyFingerprint) {
        self.name = name
        self.key = key
    }

    /// The most Unicode scalars in a Mac's name.
    static let maximumNameLength = 64

    /// The rule for a Mac's name in the words of error messages.
    public static let nameRule = "1 to \(maximumNameLength) printable characters that include a letter, digit, "
        + "punctuation mark, or symbol and do not start with a combining mark"

    /// Reports whether a Mac's name can be shown to people as it is.
    ///
    /// A valid name meets each of these conditions.
    ///
    /// - It has 1 to 64 Unicode scalars.
    /// - Its first scalar is not a mark.
    /// - It has a letter, number, punctuation, or symbol scalar other than the blank Braille pattern
    ///   U+2800 and the musical null notehead U+1D159.
    /// - It has no control, format, line or paragraph separator, private-use, surrogate,
    ///   unassigned, or default-ignorable scalar.
    ///
    /// Format scalars include the controls that reverse the direction of text. Default-ignorable
    /// scalars include the characters that have no width and the Hangul fillers. A name of only
    /// spaces, marks, or blank symbols looks empty.
    ///
    /// The check uses the Unicode tables of the running macOS. If a scalar comes from a newer
    /// Unicode version than this macOS knows, the scalar is unassigned and the name fails.
    ///
    /// - Parameter name: A name that a Mac gave for itself.
    /// - Returns: Whether the name meets every condition.
    public static func isValidName(_ name: String) -> Bool {
        let scalars = name.unicodeScalars
        guard let first = scalars.first, scalars.count <= maximumNameLength else {
            return false
        }
        return !isMark(first) && scalars.allSatisfy(isPrintable) && scalars.contains(where: isVisible)
    }

    /// Returns this Mac's name in Sharing settings in a form that a pairing accepts.
    ///
    /// - Returns: The first 64 Unicode scalars of the name, or `Mac` when they are not a valid
    ///   name.
    public static func localName() -> String {
        let scalars = (Host.current().localizedName ?? "").unicodeScalars.prefix(maximumNameLength)
        let name = String(String.UnicodeScalarView(scalars))
        return isValidName(name) ? name : "Mac"
    }

    /// Reports whether a scalar may appear in a Mac's name.
    ///
    /// A list of paired Macs that someone edited may hold names with other scalars. Escape those
    /// scalars before a terminal shows such a name.
    ///
    /// - Parameter scalar: A scalar of the name.
    /// - Returns: Whether the scalar is not default-ignorable and its general category is not a
    ///   control, format, separator of lines or paragraphs, private-use, surrogate, or unassigned
    ///   category.
    public static func isPrintable(_ scalar: Unicode.Scalar) -> Bool {
        guard !scalar.properties.isDefaultIgnorableCodePoint else {
            return false
        }
        switch scalar.properties.generalCategory {
        // A newer Unicode version may assign a scalar that this macOS does not know to a format
        // control.
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned:
            return false
        default:
            return true
        }
    }

    /// Reports whether a scalar combines with the scalar before it.
    ///
    /// - Parameter scalar: A scalar of the name.
    /// - Returns: Whether the scalar is a nonspacing, spacing, or enclosing mark.
    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark:
            true
        default:
            false
        }
    }

    /// The symbols that draw nothing.
    ///
    /// The general category of these scalars is a symbol category, and they are not
    /// default-ignorable. The rule therefore names them. The set holds the blank Braille pattern
    /// U+2800 and the musical null notehead U+1D159.
    static let blankSymbols: Set<Unicode.Scalar> = ["\u{2800}", "\u{1D159}"]

    /// Reports whether a scalar shows something on its own.
    ///
    /// - Parameter scalar: A scalar of the name.
    /// - Returns: Whether the scalar is a letter, number, punctuation, or symbol that is not in
    ///   ``blankSymbols``.
    private static func isVisible(_ scalar: Unicode.Scalar) -> Bool {
        guard !blankSymbols.contains(scalar) else {
            return false
        }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber,
             .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
             .initialPunctuation, .finalPunctuation, .otherPunctuation,
             .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
            return true
        default:
            return false
        }
    }
}
