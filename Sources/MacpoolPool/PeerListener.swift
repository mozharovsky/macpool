import Foundation
import Logging
import Network
import Synchronization

/// How the daemon listens for paired Macs.
public struct PeerSettings: Sendable {
    /// The host's name that a client Mac receives when it pairs.
    public var name: String

    /// The numeric IPv4 or IPv6 address to listen on, such as `127.0.0.1` or `::1`.
    ///
    /// The listener binds only to this address. It has no default, so a caller never opens every
    /// interface by accident. Network binds to every interface for a host name or an unspecified
    /// address. The listener therefore refuses a host name, `0.0.0.0`, and `::`. It also refuses
    /// an IPv6 zone such as `%en0` and a shortened IPv4 address such as `127.1`.
    public var address: String

    /// The TCP port, or 0 for a free port that the system picks.
    public var port: UInt16

    /// The other addresses and ports to listen on, in order.
    ///
    /// The daemon runs one listener for each address, with the same key, limits, and
    /// ``allowedSources``. ``address`` stays the first. An invitation names it unless the
    /// invitation names another address, and a Mac from an older build sees only it in a report.
    public var otherAddresses: [HostAddress]

    /// The wait before the daemon tries to listen again after this Mac's key, the list of paired
    /// clients, or the port failed, or after the listener stopped.
    ///
    /// The daemon also waits this long before it connects to its coordinator again.
    public var retryInterval: Duration

    /// The ranges of addresses that may connect, or an empty array for every address.
    ///
    /// Every listener closes a connection from another address before its TLS handshake starts.
    /// Such a connection takes no handshake place.
    public var allowedSources: [AddressRange]

    /// The name or short key of the paired host that this daemon reports to as its coordinator,
    /// or `nil` when the daemon reports to none.
    ///
    /// The daemon connects to that host and sends ``PoolRequest/report(_:)`` while it listens.
    /// The host must have paired this Mac with a code from `macpool host invite --may-host`.
    public var coordinator: String?

    /// Creates listener settings.
    ///
    /// - Parameters:
    ///   - name: The host's name for clients, or `nil` for ``PairedMac/localName()``.
    ///   - address: The numeric IP address to listen on.
    ///   - port: The TCP port, or 0 for a free port.
    ///   - otherAddresses: The other addresses and ports to listen on.
    ///   - retryInterval: The wait before another attempt to listen.
    ///   - allowedSources: The ranges of addresses that may connect, or an empty array for every
    ///     address.
    ///   - coordinator: The paired host to report to, or `nil`.
    public init(
        name: String? = nil,
        address: String,
        port: UInt16,
        otherAddresses: [HostAddress] = [],
        retryInterval: Duration = .seconds(10),
        allowedSources: [AddressRange] = [],
        coordinator: String? = nil,
    ) {
        self.name = name ?? PairedMac.localName()
        self.address = address
        self.port = port
        self.otherAddresses = otherAddresses
        self.retryInterval = retryInterval
        self.allowedSources = allowedSources
        self.coordinator = coordinator
    }

    /// The addresses and ports to listen on, with ``address`` and ``port`` first.
    public var addresses: [HostAddress] {
        [HostAddress(address: address, port: port)] + otherAddresses
    }

    /// Reports whether the listener can bind to an address.
    ///
    /// - Parameter address: An address for ``address``.
    /// - Returns: Whether the address is a numeric IPv4 address in its canonical dotted form or a
    ///   numeric IPv6 address without a zone, and is neither `0.0.0.0` nor `::`.
    public static func isValidAddress(_ address: String) -> Bool {
        PeerListener.listeningHost(for: address) != nil
    }

    /// Reports whether two texts name the same address.
    ///
    /// Addresses that ``isValidAddress(_:)`` accepts compare by their bytes. For example, `::1` and
    /// `0:0:0:0:0:0:0:1` match. Any other text, such as a host name, matches only the same text.
    ///
    /// - Returns: Whether the texts name the same address.
    public static func isSameAddress(_ first: String, _ second: String) -> Bool {
        switch (PeerListener.listeningHost(for: first), PeerListener.listeningHost(for: second)) {
        case let (.ipv4(one)?, .ipv4(other)?):
            one.rawValue == other.rawValue
        case let (.ipv6(one)?, .ipv6(other)?):
            one.rawValue == other.rawValue
        case (nil, nil):
            first == second
        default:
            false
        }
    }
}

/// A TCP listener that admits only Macs whose key the daemon trusts.
///
/// Every connection runs a TLS 1.3 handshake with ``PeerSecurity`` settings. A client with
/// another key fails the handshake and never reaches ``connections``. If ALPN chose no protocol
/// version that this build speaks, the listener closes the connection after the handshake.
///
/// A peer proves its key only at the end of the handshake, so anyone who reaches the port can
/// start one. The listener therefore gives each connection one of a limited number of places and
/// closes a new connection beyond the limit before its handshake begins. A connection whose
/// handshake does not finish in time ends, so a silent peer holds a place for a short time only.
///
/// The connections from one ``HandshakeSource`` hold fewer places than the total limit. One
/// address therefore cannot keep every place taken by opening new connections. The listener
/// closes a connection beyond its source's limit before the handshake, and that connection takes
/// no place.
///
/// A connection keeps its place after the handshake until the owner calls
/// ``HandshakePlace/release()`` on ``Peer/place``. Connections that wait in ``connections`` for
/// a busy owner therefore count against both limits, and each of them holds a file descriptor.
///
/// ``connections`` ends when ``close()`` runs or the listener fails after it was ready.
final class PeerListener: Sendable {
    /// A connection from a Mac that proved a trusted key.
    struct Peer: Sendable {
        /// The connection, ready for messages.
        let channel: MessageChannel

        /// The fingerprint of the key that the Mac proved.
        let fingerprint: KeyFingerprint

        /// The protocol version that ALPN chose.
        let version: Int

        /// The connection's place under the listener's handshake limit.
        ///
        /// The owner releases it after it decides to serve the connection, let it pair, or close
        /// it.
        let place: HandshakePlace
    }

    /// The underlying listener.
    private let listener: NWListener

    /// The port on which the listener accepts connections.
    let port: UInt16

    /// The fingerprint of the key that the listener presents.
    let hostKey: KeyFingerprint

    /// The connections that finished their handshake.
    ///
    /// The stream ends when the listener closes or fails.
    let connections: AsyncStream<Peer>

    /// The continuation that feeds ``connections``.
    private let continuation: AsyncStream<Peer>.Continuation

    /// The most connections that hold a handshake place at once in the daemon's listener.
    static let handshakeLimit = 16

    /// The most of those connections from one ``HandshakeSource`` in the daemon's listener.
    static let sourceHandshakeLimit = 4

    /// Starts listening and waits until the listener is ready.
    ///
    /// - Parameters:
    ///   - identity: This Mac's key and certificate.
    ///   - settings: The ranges of addresses that may connect, and the first address and port.
    ///   - endpoint: The address and port to listen on, or `nil` for the first of `settings`.
    ///   - logger: Receives a warning when a source's connections hold `sourceHandshakeLimit`
    ///     places and the listener refuses another one.
    ///   - now: The source of the current time for the rate of that warning.
    ///   - admits: Decides whether a key may connect. The listener calls it during every
    ///     handshake on one serial queue, so a slow call delays every handshake.
    ///   - handshakeTimeout: The longest wait for a connection's handshake.
    ///   - handshakeLimit: The most connections that run their handshake or wait for the owner
    ///     to release their place.
    ///   - sourceHandshakeLimit: The most of those connections from one ``HandshakeSource``.
    ///   - places: The places that this listener shares with other listeners, or `nil` for places
    ///     of its own under the two limits. Shared places ignore the limits.
    /// - Throws: ``PoolError/unusableIdentity(path:reason:)`` when Security rejects the key, or
    ///   ``PoolError/connection(path:reason:)`` when the address breaks the rules of
    ///   ``PeerSettings/address`` or the listener cannot start, for example because another
    ///   process holds the port.
    init(
        identity: MacIdentity,
        settings: PeerSettings,
        endpoint: HostAddress? = nil,
        logger: Logger,
        now: @escaping @Sendable () -> Date = { Date() },
        admits: @escaping @Sendable (KeyFingerprint) -> Bool,
        handshakeTimeout: Duration = .seconds(5),
        handshakeLimit: Int = PeerListener.handshakeLimit,
        sourceHandshakeLimit: Int = PeerListener.sourceHandshakeLimit,
        places shared: HandshakeCount? = nil,
    ) async throws(PoolError) {
        let endpoint = endpoint ?? HostAddress(address: settings.address, port: settings.port)
        let place = "\(endpoint.address):\(endpoint.port)"
        guard let host = Self.listeningHost(for: endpoint.address) else {
            throw .connection(
                path: place,
                reason: "the listener needs a numeric IP address, "
                    + "such as 192.0.2.20, that is not 0.0.0.0 or :: and has no zone",
            )
        }
        let parameters = try PeerSecurity.parameters(identity: identity, isServer: true, admits: admits)
        let port = NWEndpoint.Port(rawValue: endpoint.port) ?? .any
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: port)
        // Without reuse, Network refuses a port that a listener at another address holds, so two
        // addresses could not share the default port. The system still refuses a second listener
        // at the same address and port.
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw .connection(path: place, reason: "\(error)")
        }
        let (connections, continuation) = AsyncStream.makeStream(of: Peer.self)
        let places = shared ?? HandshakeCount(limit: handshakeLimit, sourceLimit: sourceHandshakeLimit)
        let rate = LockedPeerLogRate(now: now)
        let allowed = settings.allowedSources
        let neighbors = [host] + settings.addresses.compactMap { Self.listeningHost(for: $0.address) }
        listener.newConnectionHandler = { connection in
            guard Self.allows(connection.endpoint, from: allowed) else {
                let level = rate.level(of: .outsideAllowedSources, full: .warning)
                logger.log(level: level, "Refused a connection from outside the allowed sources", metadata: [
                    "address": "\(connection.endpoint)",
                ])
                connection.cancel()
                return
            }
            guard let source = HandshakeSource(connection.endpoint, listeners: neighbors) else {
                connection.cancel()
                return
            }
            let place: HandshakePlace
            do throws(HandshakeRefusal) {
                place = try places.take(from: source)
            } catch {
                if error == .sourceFull {
                    let level = rate.level(of: .tooManyHandshakes, full: .warning)
                    logger.log(level: level, "Too many handshakes from one address", metadata: [
                        "address": "\(connection.endpoint)",
                    ])
                }
                connection.cancel()
                return
            }
            Self.admit(connection, within: handshakeTimeout, holding: place, to: continuation)
        }
        let failure: String? = await withCheckedContinuation { ready in
            let once = ResumeOnce(ready)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.resume(returning: nil)
                case let .failed(error), let .waiting(error):
                    once.resume(returning: "\(error)")
                    // After a listener stops, it accepts no more connections. The end of the
                    // stream tells the owner to listen again.
                    continuation.finish()
                case .cancelled:
                    once.resume(returning: "cancelled")
                    continuation.finish()
                default:
                    break
                }
            }
            listener.start(queue: DispatchQueue(label: "macpool.peer.listener"))
        }
        guard failure == nil, let bound = listener.port?.rawValue else {
            listener.cancel()
            continuation.finish()
            throw .connection(path: place, reason: failure ?? "no port")
        }
        self.listener = listener
        self.port = bound
        hostKey = KeyFingerprint(digest: identity.keyDigest)
        self.connections = connections
        self.continuation = continuation
    }

    /// Reports whether an endpoint may connect.
    ///
    /// - Parameters:
    ///   - endpoint: A connection's remote endpoint.
    ///   - ranges: The allowed ranges, or an empty array for every address.
    /// - Returns: Whether `ranges` is empty or the endpoint is an IP address in one of them.
    static func allows(_ endpoint: NWEndpoint, from ranges: [AddressRange]) -> Bool {
        guard !ranges.isEmpty else {
            return true
        }
        guard case let .hostPort(host, _) = endpoint else {
            return false
        }
        return ranges.contains { $0.contains(host) }
    }

    /// Reads the address that the listener binds to.
    ///
    /// Network accepts shortened IPv4 forms such as `127.1`. The listener takes only the
    /// canonical dotted form. An IPv4 address in errors and logs is then the address that the
    /// listener binds.
    ///
    /// - Parameter address: The address from ``PeerSettings``.
    /// - Returns: The host, or `nil` when the address is a host name, an unspecified address, an
    ///   IPv6 address with a zone, or an IPv4 address that differs from its canonical dotted form.
    static func listeningHost(for address: String) -> NWEndpoint.Host? {
        if let ipv4 = IPv4Address(address) {
            return ipv4 != .any && address == "\(ipv4)" ? .ipv4(ipv4) : nil
        }
        if let ipv6 = IPv6Address(address), !address.contains("%") {
            return ipv6 != .any && ipv6.asIPv4 != .any ? .ipv6(ipv6) : nil
        }
        return nil
    }

    /// Runs a connection's handshake and passes the connection on once the peer proved its key.
    ///
    /// - Parameters:
    ///   - connection: A connection that the listener accepted and that has not started.
    ///   - timeout: The longest wait for the handshake.
    ///   - place: The connection's place. A failed handshake releases it, and a successful one
    ///     passes it on with the connection.
    ///   - continuation: Receives the connection after the handshake.
    private static func admit(
        _ connection: NWConnection,
        within timeout: Duration,
        holding place: HandshakePlace,
        to continuation: AsyncStream<Peer>.Continuation,
    ) {
        let outcome = HandshakeOutcome(place)
        let peer = "\(connection.endpoint)"
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                guard let place = outcome.succeed() else {
                    return
                }
                // Network finishes the handshake with a client that offers no ALPN at all.
                guard let fingerprint = PeerSecurity.peerFingerprint(of: connection),
                      let version = PeerSecurity.negotiatedVersion(of: connection) else {
                    connection.cancel()
                    place.release()
                    return
                }
                let channel = MessageChannel(connection: connection, peer: peer, start: false)
                let admitted = Peer(channel: channel, fingerprint: fingerprint, version: version, place: place)
                // The unbounded stream drops nothing today, but a dropped connection needs the
                // same cleanup as one that an ended stream refuses.
                guard case .enqueued = continuation.yield(admitted) else {
                    channel.close()
                    place.release()
                    return
                }
            case .failed, .waiting:
                _ = outcome.settle()
                connection.cancel()
            case .cancelled:
                _ = outcome.settle()
            default:
                break
            }
        }
        connection.start(queue: DispatchQueue(label: "macpool.peer.connection"))
        outcome.arm(Task {
            try? await Task.sleep(for: timeout)
            if outcome.settle() {
                connection.cancel()
            }
        })
    }

    /// Stops listening and ends ``connections``.
    ///
    /// Connections that were already accepted stay open.
    func close() {
        listener.newConnectionHandler = nil
        listener.cancel()
        continuation.finish()
    }
}

/// Why a connection gets no handshake place.
enum HandshakeRefusal: Error, Equatable {
    /// Connections hold every place.
    case full

    /// Connections from the new connection's source hold the most places that one source may
    /// hold.
    case sourceFull
}

/// The connections that hold a handshake place, in total and from each ``HandshakeSource``, up
/// to two limits.
///
/// One lock guards both counts. A source has an entry only while one of its connections holds a
/// place. The counts therefore stay small while peers change addresses.
final class HandshakeCount: Sendable {
    /// The state that the lock guards.
    private struct Counts {
        /// The number of places that connections hold.
        var total = 0

        /// The number of places that the connections from each source hold. A source that holds
        /// none has no entry.
        var bySource: [HandshakeSource: Int] = [:]
    }

    /// The most places that connections hold at once.
    private let limit: Int

    /// The most places that the connections from one source hold at once.
    private let sourceLimit: Int

    /// Both counts.
    private let counts = Mutex(Counts())

    /// Creates counts of zero.
    ///
    /// - Parameters:
    ///   - limit: The most places that connections hold at once.
    ///   - sourceLimit: The most places that the connections from one source hold at once.
    init(limit: Int, sourceLimit: Int) {
        self.limit = limit
        self.sourceLimit = sourceLimit
    }

    /// The number of sources whose connections hold places.
    ///
    /// It stays at most the number of places that connections hold.
    var sourceCount: Int {
        counts.withLock { $0.bySource.count }
    }

    /// Takes a place for a new connection unless a limit is reached.
    ///
    /// The total limit comes first. A refused connection takes no place.
    ///
    /// - Parameter source: The source of the connection.
    /// - Returns: The place. The connection's owner must release it.
    /// - Throws: ``HandshakeRefusal/full`` when every place is taken, or
    ///   ``HandshakeRefusal/sourceFull`` when the connections from `source` hold their most places.
    func take(from source: HandshakeSource) throws(HandshakeRefusal) -> HandshakePlace {
        try counts.withLock { counts throws(HandshakeRefusal) in
            guard counts.total < limit else {
                throw .full
            }
            let held = counts.bySource[source, default: 0]
            guard held < sourceLimit else {
                throw .sourceFull
            }
            counts.total += 1
            counts.bySource[source] = held + 1
        }
        return HandshakePlace(source: source, in: self)
    }

    /// Frees a place that ``take(from:)`` gave.
    ///
    /// - Parameter source: The source that the place counts for.
    fileprivate func free(from source: HandshakeSource) {
        counts.withLock { counts in
            counts.total -= 1
            let held = counts.bySource[source, default: 1] - 1
            counts.bySource[source] = held > 0 ? held : nil
        }
    }
}

/// One connection's place in a ``HandshakeCount``.
///
/// The place is taken from the moment the listener accepts the connection. It stays taken after
/// the handshake until the owner of the connection releases it.
final class HandshakePlace: Sendable {
    /// The source of the connection.
    let source: HandshakeSource

    /// The count that includes this place until its release.
    private let count: HandshakeCount

    /// Whether the place was released.
    private let isReleased = Mutex(false)

    /// Creates a place that the count already includes.
    ///
    /// - Parameters:
    ///   - source: The source of the connection.
    ///   - count: The count that includes the place.
    fileprivate init(source: HandshakeSource, in count: HandshakeCount) {
        self.source = source
        self.count = count
    }

    /// Frees the place in the total count and in its source's count unless an earlier call did.
    func release() {
        let releases = isReleased.withLock { isReleased in
            defer { isReleased = true }
            return !isReleased
        }
        if releases {
            count.free(from: source)
        }
    }
}

/// Whether a connection's handshake finished or ran out of time, whichever came first.
///
/// A handshake that fails or runs out of time releases its ``HandshakePlace`` when the outcome
/// settles. A successful handshake keeps the place for the connection. Settling also cancels the
/// timer, because the timer holds the connection until it ends.
final class HandshakeOutcome: Sendable {
    /// The state that the lock guards.
    private struct State {
        /// Whether the outcome is settled.
        var isSettled = false

        /// The task that ends the handshake when it runs out of time.
        var timer: Task<Void, Never>?
    }

    /// The outcome's state.
    private let state = Mutex(State())

    /// The place of the handshake's connection.
    private let place: HandshakePlace

    /// Creates an outcome that is not settled yet.
    ///
    /// - Parameter place: The place of the handshake's connection.
    init(_ place: HandshakePlace) {
        self.place = place
    }

    /// Keeps the timer of the handshake, or cancels it when the outcome is already settled.
    ///
    /// - Parameter timer: The task that ends the handshake when it runs out of time.
    func arm(_ timer: Task<Void, Never>) {
        let isSettled = state.withLock { state in
            if !state.isSettled {
                state.timer = timer
            }
            return state.isSettled
        }
        if isSettled {
            timer.cancel()
        }
    }

    /// Settles a failed handshake unless an earlier call settled the outcome, cancels the
    /// timer, and releases the place.
    ///
    /// - Returns: Whether this call settled the outcome.
    func settle() -> Bool {
        let isFirst = settleOnce()
        if isFirst {
            place.release()
        }
        return isFirst
    }

    /// Settles a successful handshake unless an earlier call settled the outcome, and cancels
    /// the timer.
    ///
    /// - Returns: The place, or `nil` when an earlier call settled the outcome. The place stays
    ///   taken.
    func succeed() -> HandshakePlace? {
        settleOnce() ? place : nil
    }

    /// Marks the outcome settled and cancels the timer.
    ///
    /// - Returns: Whether this call settled the outcome.
    private func settleOnce() -> Bool {
        let settled = state.withLock { state -> (isFirst: Bool, timer: Task<Void, Never>?) in
            guard !state.isSettled else {
                return (false, nil)
            }
            state.isSettled = true
            defer { state.timer = nil }
            return (true, state.timer)
        }
        settled.timer?.cancel()
        return settled.isFirst
    }
}
