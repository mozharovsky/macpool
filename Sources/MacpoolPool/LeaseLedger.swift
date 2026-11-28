import Foundation
import MacpoolVM

/// The limits and timings by which the daemon schedules leases.
public struct PoolPolicy: Sendable, Equatable {
    /// The largest number of slots, which is the number of macOS VMs that macOS allows per host.
    public static let maximumSlots = 2

    /// The number of VMs that run at once, from 1 to ``maximumSlots``.
    public var slots: Int

    /// The number of times the daemon boots a lease's VM again before it ends the lease.
    public var maximumRestarts: Int

    /// The wait before the first restart. Each later restart waits twice as long as the one before,
    /// up to ``longestRestartDelay``.
    public var firstRestartDelay: Duration

    /// The longest wait before a restart.
    public var longestRestartDelay: Duration

    /// How long a lease that needs a client survives without one.
    ///
    /// A client whose connection broke because the daemon stopped reattaches within this time. So
    /// does a paired client whose connection broke. A lease whose local client disconnected ends
    /// at once.
    ///
    /// The daemon counts only the time that this Mac stays awake, so a sleep of this Mac or a new
    /// system time does not use up the grace.
    public var reattachGrace: Duration

    /// Creates a policy.
    ///
    /// - Parameters:
    ///   - slots: The number of VMs that run at once, from 1 to ``maximumSlots``.
    ///   - maximumRestarts: The number of restarts before a lease ends.
    ///   - firstRestartDelay: The wait before the first restart.
    ///   - longestRestartDelay: The longest wait before a restart.
    ///   - reattachGrace: How long a lease waits for its client to reattach.
    public init(
        slots: Int = maximumSlots,
        maximumRestarts: Int = 3,
        firstRestartDelay: Duration = .seconds(5),
        longestRestartDelay: Duration = .seconds(60),
        reattachGrace: Duration = .seconds(60),
    ) {
        self.slots = slots
        self.maximumRestarts = maximumRestarts
        self.firstRestartDelay = firstRestartDelay
        self.longestRestartDelay = longestRestartDelay
        self.reattachGrace = reattachGrace
    }

    /// Computes the wait before a restart.
    ///
    /// - Parameter restarts: The number of restarts that the lease already had.
    /// - Returns: The first delay doubled once per earlier restart, capped at the longest delay.
    func restartDelay(after restarts: Int) -> Duration {
        var delay = firstRestartDelay
        for _ in 0 ..< max(0, restarts) where delay < longestRestartDelay {
            delay *= 2
        }
        return min(delay, longestRestartDelay)
    }

    /// Reports whether a policy boots a VM again after an outcome.
    ///
    /// - Parameters:
    ///   - policy: The lease's restart policy.
    ///   - outcome: How the VM's run ended.
    /// - Returns: Whether the lease's VM boots again, before the restart limit applies.
    static func restarts(_ policy: RestartPolicy, after outcome: MachineOutcome) -> Bool {
        switch (policy, outcome) {
        case (.never, _):
            false
        case (.onFailure, .failed), (.onFailure, .lost):
            true
        case (.onFailure, .requested), (.onFailure, .guestShutdown):
            false
        case (.always, _):
            true
        }
    }
}

/// A connection of a client to the daemon, numbered within one daemon process.
struct ClientID: Hashable, Sendable, Comparable {
    /// The connection's number.
    let value: UInt64

    /// Orders clients by their number.
    ///
    /// - Parameters:
    ///   - lhs: The first client.
    ///   - rhs: The second client.
    /// - Returns: Whether the first client connected before the second.
    static func < (lhs: ClientID, rhs: ClientID) -> Bool {
        lhs.value < rhs.value
    }
}

/// A lease that holds a slot, as the daemon stores it.
struct LeaseRecord: Codable, Sendable, Equatable {
    /// The lease's identifier.
    let id: LeaseID

    /// Who requested the lease and may act on it.
    let owner: LeaseOwner

    /// The terms from the request.
    let terms: LeaseTerms

    /// The name of the source that a paired client asked for, or `nil` for a local request.
    let sourceName: String?

    /// The lease's stage.
    var phase: LeasePhase

    /// The guest's address while the VM is ready.
    var address: String?

    /// The time at which the lease got its slot.
    let grantedAt: Date

    /// The expiry, which the first ready status sets and each renewal moves.
    var expiresAt: Date?

    /// The number of times the VM booted again.
    var restarts: Int

    /// The time of the next boot while the lease waits to restart.
    var restartAt: Date?

    /// Why the lease ended, once it is stopping.
    var endReason: String?

    /// The process identifier of the current supervisor, when the daemon started one.
    var supervisorProcessID: Int32?

    /// The fingerprint of the coordinator whose grant started the lease, or `nil` for a lease that
    /// no coordinator placed.
    ///
    /// The host admits the lease's owner without a record while the list of paired hosts names
    /// this coordinator.
    var introducedBy: KeyFingerprint?

    /// The JSON keys of a record.
    private enum CodingKeys: String, CodingKey {
        /// The `id` key.
        case id
        /// The `owner` key.
        case owner
        /// The `terms` key.
        case terms
        /// The `source_name` key.
        case sourceName = "source_name"
        /// The `phase` key.
        case phase
        /// The `address` key.
        case address
        /// The `granted_at` key.
        case grantedAt = "granted_at"
        /// The `expires_at` key.
        case expiresAt = "expires_at"
        /// The `restarts` key.
        case restarts
        /// The `restart_at` key.
        case restartAt = "restart_at"
        /// The `end_reason` key.
        case endReason = "end_reason"
        /// The `supervisor_pid` key.
        case supervisorProcessID = "supervisor_pid"
        /// The `introduced_by` key.
        case introducedBy = "introduced_by"
    }

    /// Whether the lease ends when it has no client.
    ///
    /// A detached lease outlives its client once its VM was ready, because the client then knows
    /// the lease's identifier.
    var needsClient: Bool {
        !(terms.detached && expiresAt != nil)
    }
}

/// The decoding of stored records, which also reads records from before lease owners.
extension LeaseRecord {
    /// Decodes a record that names its owner.
    ///
    /// - Parameter decoder: The decoder to read from.
    /// - Throws: `DecodingError` when a field is missing or malformed.
    init(from decoder: any Decoder) throws {
        try self.init(from: decoder, defaultOwner: nil)
    }

    /// Decodes a record from a format that may predate owners.
    ///
    /// - Parameters:
    ///   - decoder: The decoder to read from.
    ///   - defaultOwner: The owner of a record without one, or `nil` when every record names its
    ///     owner.
    /// - Throws: `DecodingError` when a field is missing or malformed.
    init(from decoder: any Decoder, defaultOwner: LeaseOwner?) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let owner = try container.decodeIfPresent(LeaseOwner.self, forKey: .owner) ?? defaultOwner else {
            throw DecodingError.keyNotFound(CodingKeys.owner, DecodingError.Context(
                codingPath: container.codingPath,
                debugDescription: "a lease has no owner",
            ))
        }
        try self.init(
            id: container.decode(LeaseID.self, forKey: .id),
            owner: owner,
            terms: container.decode(LeaseTerms.self, forKey: .terms),
            sourceName: container.decodeIfPresent(String.self, forKey: .sourceName),
            phase: container.decode(LeasePhase.self, forKey: .phase),
            address: container.decodeIfPresent(String.self, forKey: .address),
            grantedAt: container.decode(Date.self, forKey: .grantedAt),
            expiresAt: container.decodeIfPresent(Date.self, forKey: .expiresAt),
            restarts: container.decode(Int.self, forKey: .restarts),
            restartAt: container.decodeIfPresent(Date.self, forKey: .restartAt),
            endReason: container.decodeIfPresent(String.self, forKey: .endReason),
            supervisorProcessID: container.decodeIfPresent(Int32.self, forKey: .supervisorProcessID),
            introducedBy: container.decodeIfPresent(KeyFingerprint.self, forKey: .introducedBy),
        )
    }
}

/// The durable part of the pool, which the daemon writes after every change.
///
/// Version 2 stores each lease's owner. A version 1 file predates paired clients, so its leases
/// belong to the local user.
///
/// A coordinator also stores the requests that wait for a host. A file without them loads with
/// an empty queue, and a build that predates them ignores them.
struct PoolState: Codable, Sendable, Equatable {
    /// The state file's format version.
    static let currentVersion = 2

    /// The format version before lease owners, which the daemon still reads.
    static let unownedVersion = 1

    /// The format version of the stored file.
    var version: Int

    /// The leases that hold a slot, ordered by identifier.
    var leases: [LeaseRecord]

    /// The requests in the coordinator's queue, in queue order.
    var placements: [PlacementQueue.StoredRequest] = []

    /// The JSON keys of the state.
    private enum CodingKeys: String, CodingKey {
        /// The format version.
        case version
        /// The leases.
        case leases
        /// The coordinator's queue.
        case placements
    }

    /// An empty state in the current format.
    static let empty = PoolState(version: currentVersion, leases: [])

    /// Creates a state.
    ///
    /// - Parameters:
    ///   - version: The format version.
    ///   - leases: The leases that hold a slot, ordered by identifier.
    ///   - placements: The requests in the coordinator's queue, in queue order.
    init(version: Int, leases: [LeaseRecord], placements: [PlacementQueue.StoredRequest] = []) {
        self.version = version
        self.leases = leases
        self.placements = placements
    }

    /// Decodes a state whose file may predate the coordinator's queue.
    ///
    /// - Parameter decoder: The decoder to read from.
    /// - Throws: `DecodingError` when a field is missing or malformed.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        leases = try container.decode([LeaseRecord].self, forKey: .leases)
        placements = try container.decodeIfPresent([PlacementQueue.StoredRequest].self, forKey: .placements) ?? []
    }
}

/// A request that waits for a slot.
struct QueuedRequest: Sendable, Equatable {
    /// The arrival number, which orders requests with the same priority.
    let ticket: UInt64

    /// The client that waits.
    ///
    /// A connection of the same owner takes the request over when it sends the same
    /// ``LeaseTerms/requestID``.
    var client: ClientID

    /// Who requested the lease.
    let owner: LeaseOwner

    /// The requested terms.
    let terms: LeaseTerms

    /// The name of the source that a paired client asked for, or `nil` for a local request.
    let sourceName: String?

    /// The fingerprint of the coordinator whose grant the request used, or `nil`.
    var introducedBy: KeyFingerprint?

    /// The arrival time.
    let since: Date

    /// The position that the client last heard, or `nil` before the first notice.
    var notifiedPosition: Int?
}

/// A lease that needs a client and waits for one to attach.
struct Orphan: Equatable {
    /// When the lease lost its client, or when the daemon started, on a clock that stops while
    /// this Mac sleeps.
    let since: SuspendingClock.Instant

    /// The reason with which the lease ends unless a client attaches within
    /// ``PoolPolicy/reattachGrace``.
    let reason: String
}

/// The guest of a lease that takes a stream.
struct StreamTarget: Equatable {
    /// The lease as the client that asked sees it.
    let lease: LeaseSummary

    /// The guest's IP address.
    let address: String
}

/// A step that the daemon performs after the ledger changed.
enum LedgerAction: Sendable, Equatable {
    /// Sends a reply to a client.
    ///
    /// - Parameters:
    ///   - client: The receiving client.
    ///   - reply: The reply.
    case notify(ClientID, PoolReply)

    /// Clones the source when the lease has no usable clone and starts a supervisor.
    ///
    /// - Parameter id: The lease.
    case launch(LeaseID)

    /// Asks the lease's supervisor to stop the VM.
    ///
    /// - Parameter id: The lease.
    case stop(LeaseID)

    /// Deletes the lease's clone once no process holds it and reports ``LeaseLedger/discarded(_:now:)``.
    ///
    /// - Parameter id: The lease.
    case discard(LeaseID)

    /// Connects to the supervisor that a lease had before the daemon started.
    ///
    /// - Parameter id: The lease.
    case reconnect(LeaseID)
}

/// The pool's leases and queue, with every scheduling decision and no input or output.
///
/// The daemon feeds the ledger with requests, supervisor reports, and the time, and performs the
/// ``LedgerAction`` values that each call returns. Every method takes the current time, so tests
/// drive the ledger through any sequence of events without waiting.
///
/// A lease holds its slot from the moment it leaves the queue until the daemon deletes its clone.
/// The queue orders requests by priority and then by arrival.
///
/// Each request names its ``LeaseOwner``. A paired client acts only on its own leases, and the
/// ledger answers its calls about any other lease as if that lease did not exist.
struct LeaseLedger {
    /// The limits and timings.
    let policy: PoolPolicy

    /// The data directory, which names each lease's clone.
    let directory: PoolDirectory

    /// The leases that hold a slot.
    private(set) var leases: [LeaseID: LeaseRecord]

    /// The requests that wait for a slot, in the order they will get one.
    private(set) var queue: [QueuedRequest] = []

    /// The client that each lease reports to.
    private(set) var clients: [LeaseID: ClientID] = [:]

    /// The leases that need a client and wait for one to attach.
    private(set) var orphans: [LeaseID: Orphan] = [:]

    /// The arrival number of the next request.
    private var nextTicket: UInt64 = 0

    /// Creates a ledger from stored state.
    ///
    /// - Parameters:
    ///   - policy: The limits and timings.
    ///   - directory: The data directory.
    ///   - state: The stored leases, which ``recover(awake:)`` resumes. Each lease appears once, as in
    ///     a state that ``PoolStore/load()`` returns.
    init(policy: PoolPolicy, directory: PoolDirectory, state: PoolState = .empty) {
        self.policy = policy
        self.directory = directory
        leases = Dictionary(uniqueKeysWithValues: state.leases.map { ($0.id, $0) })
    }

    /// The durable part of the ledger.
    var state: PoolState {
        PoolState(version: PoolState.currentVersion, leases: leases.values.sorted { $0.id < $1.id })
    }

    /// Queues a lease request and grants slots that are free.
    ///
    /// - Parameters:
    ///   - terms: The requested terms, which the caller already validated.
    ///   - client: The client that waits for the lease.
    ///   - owner: Who requests the lease and later acts on it.
    ///   - sourceName: The name of the source that a paired client asked for, or `nil` for a
    ///     local request.
    ///   - introducedBy: The coordinator whose grant the request used, or `nil`.
    ///   - now: The current time.
    /// - Returns: The replies and launches that follow.
    mutating func request(
        _ terms: LeaseTerms,
        from client: ClientID,
        owner: LeaseOwner,
        sourceName: String? = nil,
        introducedBy: KeyFingerprint? = nil,
        now: Date,
    ) -> [LedgerAction] {
        let request = QueuedRequest(
            ticket: nextTicket,
            client: client,
            owner: owner,
            terms: terms,
            sourceName: sourceName,
            introducedBy: introducedBy,
            since: now,
        )
        nextTicket += 1
        let index = queue.firstIndex { $0.terms.priority < terms.priority } ?? queue.endIndex
        queue.insert(request, at: index)
        return schedule(now: now)
    }

    /// Gives an owner's request to a new connection.
    ///
    /// A queued request keeps its place, and the new connection hears its position. If the request
    /// got a slot before its connection broke, the new connection attaches to the lease and hears
    /// its stage. The request then starts no second lease.
    ///
    /// - Parameters:
    ///   - requestID: The identifier in the request's terms, or `nil`.
    ///   - owner: Who sent the request.
    ///   - client: The new connection.
    ///   - now: The current time.
    /// - Returns: The replies that follow, or `nil` when no queued request and no live lease of
    ///   the owner has the identifier.
    mutating func takeOver(
        _ requestID: UUID?,
        of owner: LeaseOwner,
        by client: ClientID,
        now: Date,
    ) -> [LedgerAction]? {
        guard requestID != nil else {
            return nil
        }
        if let index = queue.firstIndex(where: { $0.owner == owner && $0.terms.requestID == requestID }) {
            queue[index].client = client
            queue[index].notifiedPosition = nil
            return schedule(now: now)
        }
        let granted = leases.values.first {
            $0.owner == owner && $0.phase != .stopping && $0.terms.requestID == requestID
        }
        return granted.flatMap { try? attach($0.id, client: client, owner: owner) }
    }

    /// Counts the requests of an owner that wait for a slot.
    ///
    /// - Parameter owner: The local user or a paired client.
    /// - Returns: The number of the owner's requests in the queue.
    func waitingRequests(of owner: LeaseOwner) -> Int {
        queue.count { $0.owner == owner }
    }

    /// Returns the leases of an owner that have not begun to end.
    ///
    /// - Parameter owner: The local user or a paired client.
    /// - Returns: The leases' identifiers in ascending order.
    func liveLeases(of owner: LeaseOwner) -> [LeaseID] {
        leases.values.filter { $0.owner == owner && $0.phase != .stopping }.map(\.id).sorted()
    }

    /// Withdraws a disconnected client's requests and handles the leases that needed it.
    ///
    /// A local client's leases end at once. A paired client's leases wait
    /// ``PoolPolicy/reattachGrace`` for a connection of the same Mac to attach.
    ///
    /// - Parameters:
    ///   - client: The client whose connection ended.
    ///   - owner: Who the client acted for.
    ///   - awake: The current time on a clock that stops while this Mac sleeps.
    /// - Returns: The stops, discards, and position notices that follow.
    mutating func clientDisconnected(
        _ client: ClientID,
        owner: LeaseOwner,
        awake: SuspendingClock.Instant,
    ) -> [LedgerAction] {
        queue.removeAll { $0.client == client }
        var actions: [LedgerAction] = []
        for (id, holder) in clients.sorted(by: { $0.key < $1.key }) where holder == client {
            clients[id] = nil
            guard leases[id]?.needsClient == true else {
                continue
            }
            if owner == .local {
                actions += end(id, reason: "the client disconnected")
            } else {
                let seconds = Int(policy.reattachGrace / .seconds(1))
                orphans[id] = Orphan(
                    since: awake,
                    reason: "the client disconnected and did not reattach within \(seconds) seconds",
                )
            }
        }
        return actions + notifyPositions()
    }

    /// Reports whether a client waits for a lease or receives a lease's replies.
    ///
    /// - Parameter client: The client.
    /// - Returns: Whether the queue holds a request of the client or a lease reports to it.
    func isBusy(_ client: ClientID) -> Bool {
        queue.contains { $0.client == client } || clients.values.contains(client)
    }

    /// Finds the guest address of a lease that takes streams.
    ///
    /// - Parameters:
    ///   - id: The lease.
    ///   - owner: Who asks for the stream.
    /// - Returns: The lease as the owner sees it, and the guest's address.
    /// - Throws: ``PoolError/unknownLease(id:)`` when no such lease holds a slot or the owner may
    ///   not act on it, ``PoolError/leaseEnding(id:)`` when it is stopping, or
    ///   ``PoolError/invalidRequest(reason:)`` when its VM is not ready.
    func streamTarget(_ id: LeaseID, for owner: LeaseOwner) throws(PoolError) -> StreamTarget {
        let record = try record(id, for: owner)
        guard record.phase != .stopping else {
            throw .leaseEnding(id: id.rawValue)
        }
        guard record.phase == .ready, let address = record.address else {
            throw .invalidRequest(reason: "lease \(id) is \(record.phase.rawValue), and only a ready lease takes "
                + "connections")
        }
        return StreamTarget(lease: summary(of: record, for: owner), address: address)
    }

    /// Attaches a client to a lease, for example after the daemon restarted.
    ///
    /// A paired client may attach to its own lease while another connection of the same Mac is
    /// attached. The Mac may have lost that connection without the host noticing yet. The earlier
    /// connection then receives a failure and no more replies about the lease.
    ///
    /// - Parameters:
    ///   - id: The lease.
    ///   - client: The client that takes over the lease's replies.
    ///   - owner: Who the client acts for.
    /// - Returns: A reply that tells the client the lease's current stage.
    /// - Throws: ``PoolError/unknownLease(id:)`` when no such lease holds a slot or the owner may
    ///   not act on it, ``PoolError/leaseEnding(id:)`` when it is stopping, or
    ///   ``PoolError/leaseAttached(id:)`` when another client is attached and the lease does not
    ///   belong to the paired client that asks.
    mutating func attach(_ id: LeaseID, client: ClientID, owner: LeaseOwner) throws(PoolError) -> [LedgerAction] {
        let record = try record(id, for: owner)
        guard record.phase != .stopping else {
            throw .leaseEnding(id: id.rawValue)
        }
        var actions: [LedgerAction] = []
        if let holder = clients[id], holder != client {
            guard owner != .local, owner == record.owner else {
                throw .leaseAttached(id: id.rawValue)
            }
            actions.append(.notify(holder, .failure("another connection of this Mac attached to lease \(id)")))
        }
        clients[id] = client
        orphans[id] = nil
        let summary = summary(of: record)
        switch record.phase {
        case .ready:
            return actions + [.notify(client, .ready(summary))]
        case .starting, .restarting, .stopping:
            return actions + [.notify(client, .starting(summary))]
        }
    }

    /// Ends a lease on a client's request.
    ///
    /// A lease that is already stopping stays as it is.
    ///
    /// - Parameters:
    ///   - id: The lease.
    ///   - owner: Who asks for the release.
    ///   - reason: Why the lease ends, which its client receives.
    /// - Returns: The notice, stop, or discard that follows.
    /// - Throws: ``PoolError/unknownLease(id:)`` when no such lease holds a slot or the owner may
    ///   not act on it.
    mutating func release(_ id: LeaseID, owner: LeaseOwner, reason: String) throws(PoolError) -> [LedgerAction] {
        _ = try record(id, for: owner)
        return end(id, reason: reason)
    }

    /// Moves a lease's expiry to its time to live after now.
    ///
    /// A lease whose VM was never ready has no expiry yet, so the call leaves it unchanged.
    ///
    /// If another client is attached to the lease, it receives the new expiry too. Its
    /// `macpool lease` tries to attach again until that expiry when the connection breaks.
    ///
    /// - Parameters:
    ///   - id: The lease.
    ///   - client: The client that asks for the renewal.
    ///   - owner: Who the client acts for.
    ///   - now: The current time.
    /// - Returns: A `renewed` reply for `client`, and one for the attached client when the expiry
    ///   moved.
    /// - Throws: ``PoolError/unknownLease(id:)`` when no such lease holds a slot or the owner may
    ///   not act on it, or ``PoolError/leaseEnding(id:)`` when it is stopping.
    mutating func renew(
        _ id: LeaseID,
        client: ClientID,
        owner: LeaseOwner,
        now: Date,
    ) throws(PoolError) -> [LedgerAction] {
        var record = try record(id, for: owner)
        guard record.phase != .stopping else {
            throw .leaseEnding(id: id.rawValue)
        }
        var actions: [LedgerAction] = []
        if record.expiresAt != nil {
            record.expiresAt = now.addingTimeInterval(TimeInterval(record.terms.timeToLive))
            leases[id] = record
            if let holder = clients[id], holder != client {
                actions.append(.notify(holder, .renewed(summary(of: record))))
            }
        }
        return [.notify(client, .renewed(summary(of: record, for: owner)))] + actions
    }

    /// Records the process of a lease's new supervisor.
    ///
    /// - Parameters:
    ///   - id: The lease.
    ///   - processID: The supervisor's process identifier.
    mutating func supervisorLaunched(_ id: LeaseID, processID: Int32) {
        leases[id]?.supervisorProcessID = processID
    }

    /// Applies a status that a lease's supervisor reported.
    ///
    /// The first ready status starts the lease's time to live. A ready status after a restart
    /// keeps the expiry.
    ///
    /// - Parameters:
    ///   - id: The lease.
    ///   - status: The supervisor's status.
    ///   - now: The current time.
    /// - Returns: The replies, restarts, or discards that follow.
    mutating func supervisorReported(_ id: LeaseID, _ status: SupervisorStatus, now: Date) -> [LedgerAction] {
        guard var record = leases[id] else {
            return []
        }
        switch status.phase {
        case .booting:
            return []
        case .exited:
            return machineExited(id, status.outcome ?? .lost, now: now)
        case .ready:
            guard record.phase == .starting, let address = status.address else {
                return []
            }
            record.phase = .ready
            record.address = address
            if record.expiresAt == nil {
                record.expiresAt = now.addingTimeInterval(TimeInterval(record.terms.timeToLive))
            }
            leases[id] = record
            if !record.needsClient {
                // A detached lease outlives its client from now on, so the reattach grace ends.
                orphans[id] = nil
            }
            guard let client = clients[id] else {
                return []
            }
            return [.notify(client, .ready(summary(of: record)))]
        }
    }

    /// Applies the end of a lease's VM run.
    ///
    /// A stopping lease goes on to discard its clone. Any other lease restarts when its policy
    /// allows and its restarts are not used up, and ends otherwise.
    ///
    /// - Parameters:
    ///   - id: The lease.
    ///   - outcome: How the run ended.
    ///   - now: The current time.
    /// - Returns: The replies and discards that follow.
    mutating func machineExited(_ id: LeaseID, _ outcome: MachineOutcome, now: Date) -> [LedgerAction] {
        guard var record = leases[id] else {
            return []
        }
        // The process identifier stays until the next launch or the discard, because the daemon
        // may still need to signal a supervisor that has not exited yet.
        record.address = nil
        leases[id] = record
        switch record.phase {
        case .stopping:
            return [.discard(id)]
        case .restarting:
            return []
        case .starting, .ready:
            break
        }
        let allowed = PoolPolicy.restarts(record.terms.restartPolicy, after: outcome)
        guard allowed, record.restarts < policy.maximumRestarts else {
            let suffix = allowed ? " after \(record.restarts) restarts" : ""
            return end(
                id,
                reason: outcome.description + suffix,
                pairedClientReason: outcome.descriptionForPairedClients + suffix,
                machineExited: true,
            )
        }
        record.phase = .restarting
        record.restartAt = now.addingTimeInterval(policy.restartDelay(after: record.restarts) / .seconds(1))
        record.restarts += 1
        leases[id] = record
        guard let client = clients[id] else {
            return []
        }
        let reason = record.owner == .local ? outcome.description : outcome.descriptionForPairedClients
        return [.notify(client, .restarting(summary(of: record), reason: reason))]
    }

    /// Ends a lease whose boot cannot succeed, without a restart.
    ///
    /// A failure to prepare the clone does not go away on its own, so restarting would only keep
    /// the slot busy.
    ///
    /// A paired client receives ``MachineOutcome/hiddenFailure`` instead of the reason, because
    /// the reason may name host paths.
    ///
    /// - Parameters:
    ///   - id: The lease.
    ///   - reason: Why the boot cannot succeed.
    /// - Returns: The notice and the discard that follow.
    mutating func bootFailed(_ id: LeaseID, reason: String) -> [LedgerAction] {
        end(id, reason: reason, pairedClientReason: MachineOutcome.hiddenFailure, machineExited: true)
    }

    /// Removes a lease whose clone the daemon deleted and grants its slot.
    ///
    /// - Parameters:
    ///   - id: The lease.
    ///   - now: The current time.
    /// - Returns: The replies and launches that follow.
    mutating func discarded(_ id: LeaseID, now: Date) -> [LedgerAction] {
        leases[id] = nil
        clients[id] = nil
        orphans[id] = nil
        return schedule(now: now)
    }

    /// Applies expiries, restart times, and the reattach grace.
    ///
    /// - Parameters:
    ///   - now: The current system time, which expiries and restart times use.
    ///   - awake: The current time on a clock that stops while this Mac sleeps, which the reattach
    ///     grace uses.
    /// - Returns: The stops, discards, launches, and replies that follow.
    mutating func tick(now: Date, awake: SuspendingClock.Instant) -> [LedgerAction] {
        var actions: [LedgerAction] = []
        for id in leases.keys.sorted() {
            guard var record = leases[id], record.phase != .stopping else {
                continue
            }
            if let expiresAt = record.expiresAt, expiresAt <= now {
                actions += end(id, reason: "the lease expired")
                continue
            }
            if let orphan = orphans[id], orphan.since.duration(to: awake) >= policy.reattachGrace {
                actions += end(id, reason: orphan.reason)
                continue
            }
            if record.phase == .restarting, let restartAt = record.restartAt, restartAt <= now {
                record.phase = .starting
                record.restartAt = nil
                leases[id] = record
                if let client = clients[id] {
                    actions.append(.notify(client, .starting(summary(of: record))))
                }
                actions.append(.launch(id))
            }
        }
        return actions
    }

    /// Resumes stored leases after the daemon starts.
    ///
    /// Leases whose VM may still run reconnect to their supervisors. Leases that need a client
    /// get the reattach grace. Leases that wait to restart keep their restart time.
    ///
    /// - Parameter awake: The current time on a clock that stops while this Mac sleeps.
    /// - Returns: The reconnects that follow.
    mutating func recover(awake: SuspendingClock.Instant) -> [LedgerAction] {
        var actions: [LedgerAction] = []
        for id in leases.keys.sorted() {
            guard let record = leases[id] else {
                continue
            }
            if record.needsClient, record.phase != .stopping {
                orphans[id] = Orphan(since: awake, reason: "no client reattached after the daemon started")
            }
            switch record.phase {
            case .starting, .ready, .stopping:
                actions.append(.reconnect(id))
            case .restarting:
                break
            }
        }
        return actions
    }

    /// Describes the pool as an owner may see it.
    ///
    /// A paired client sees only its own leases and requests. Its requests keep their positions
    /// in the whole queue. The local user sees the host paths of every lease and request.
    ///
    /// - Parameter owner: Who asks.
    /// - Returns: The slots, the visible leases ordered by identifier, and the visible requests in
    ///   grant order.
    func summary(for owner: LeaseOwner) -> PoolSummary {
        PoolSummary(
            slots: policy.slots,
            leases: leases.values
                .filter { owner.mayAct(on: $0.owner) }
                .sorted { $0.id < $1.id }
                .map { summary(of: $0, for: owner) },
            queue: queue.enumerated().filter { owner.mayAct(on: $1.owner) }.map { index, request in
                QueuedSummary(
                    position: index + 1,
                    source: owner == .local ? request.terms.source : request.sourceName ?? "",
                    priority: request.terms.priority,
                    since: request.since,
                )
            },
        )
    }

    /// Finds a lease that an owner may act on.
    ///
    /// - Parameters:
    ///   - id: The lease.
    ///   - owner: Who asks.
    /// - Returns: The stored lease.
    /// - Throws: ``PoolError/unknownLease(id:)`` when no such lease holds a slot or the owner may
    ///   not act on it, so a paired client learns nothing about the leases of others.
    private func record(_ id: LeaseID, for owner: LeaseOwner) throws(PoolError) -> LeaseRecord {
        guard let record = leases[id], owner.mayAct(on: record.owner) else {
            throw .unknownLease(id: id.rawValue)
        }
        return record
    }

    /// Describes one lease for the notices to its client.
    ///
    /// The notices about a paired client's lease name no host path, even if a local client
    /// attached to the lease.
    ///
    /// - Parameter record: The stored lease.
    /// - Returns: The lease as its owner sees it.
    func summary(of record: LeaseRecord) -> LeaseSummary {
        summary(of: record, for: record.owner)
    }

    /// Describes one lease as an owner sees it.
    ///
    /// A paired client sees the source's name, and no clone or guest address.
    ///
    /// - Parameters:
    ///   - record: The stored lease.
    ///   - viewer: Who receives the summary.
    /// - Returns: The lease as the viewer sees it. The source is empty if a paired client's lease
    ///   has no source name. Only a state file from an older build holds such a lease.
    func summary(of record: LeaseRecord, for viewer: LeaseOwner) -> LeaseSummary {
        let isLocal = viewer == .local
        return LeaseSummary(
            id: record.id,
            source: isLocal ? record.terms.source : record.sourceName ?? "",
            bundle: isLocal ? directory.bundle(for: record.id).root.path(percentEncoded: false) : nil,
            phase: record.phase,
            address: isLocal ? record.address : nil,
            expiresAt: record.expiresAt,
            restarts: record.restarts,
            detached: record.terms.detached,
            priority: record.terms.priority,
        )
    }

    /// Grants free slots to the requests at the head of the queue.
    ///
    /// - Parameter now: The current time.
    /// - Returns: The replies and launches for the granted requests and the new queue positions.
    private mutating func schedule(now: Date) -> [LedgerAction] {
        var actions: [LedgerAction] = []
        while leases.count < policy.slots, !queue.isEmpty {
            let request = queue.removeFirst()
            var id = LeaseID.random()
            while leases[id] != nil {
                id = LeaseID.random()
            }
            let record = LeaseRecord(
                id: id,
                owner: request.owner,
                terms: request.terms,
                sourceName: request.sourceName,
                phase: .starting,
                grantedAt: now,
                restarts: 0,
                introducedBy: request.introducedBy,
            )
            leases[id] = record
            clients[id] = request.client
            actions.append(.notify(request.client, .starting(summary(of: record))))
            actions.append(.launch(id))
        }
        return actions + notifyPositions()
    }

    /// Tells each waiting client its position when it changed since the last notice.
    ///
    /// - Returns: The position replies.
    private mutating func notifyPositions() -> [LedgerAction] {
        var actions: [LedgerAction] = []
        for index in queue.indices where queue[index].notifiedPosition != index + 1 {
            queue[index].notifiedPosition = index + 1
            actions.append(.notify(queue[index].client, .queued(position: index + 1)))
        }
        return actions
    }

    /// Ends a lease and tells its client.
    ///
    /// A lease whose VM may run gets a stop. A lease whose VM already exited, or that waits to
    /// restart, has no VM, so its clone goes at once.
    ///
    /// - Parameters:
    ///   - id: The lease.
    ///   - reason: Why the lease ends.
    ///   - pairedClientReason: The reason that the client of a paired client's lease receives
    ///     instead, or `nil` when `reason` names no host path.
    ///   - machineExited: Whether the caller knows that the VM's run already ended.
    /// - Returns: The notice and the stop or discard, or nothing for a lease that already stops.
    private mutating func end(
        _ id: LeaseID,
        reason: String,
        pairedClientReason: String? = nil,
        machineExited: Bool = false,
    ) -> [LedgerAction] {
        guard var record = leases[id], record.phase != .stopping else {
            return []
        }
        let machineMayRun = !machineExited && record.phase != .restarting
        record.phase = .stopping
        record.endReason = reason
        record.address = nil
        record.restartAt = nil
        leases[id] = record
        orphans[id] = nil
        var actions: [LedgerAction] = []
        if let client = clients.removeValue(forKey: id) {
            let shown = record.owner == .local ? reason : pairedClientReason ?? reason
            actions.append(.notify(client, .ended(id, reason: shown)))
        }
        actions.append(machineMayRun ? .stop(id) : .discard(id))
        return actions
    }
}
