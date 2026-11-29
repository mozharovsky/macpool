import MacpoolPool

/// The hosts that `macpool lease` tries when it cannot reach the host in `--pool`.
///
/// The candidates are the hosts that this Mac paired with directly, in the order of
/// `macpool pool list`. A host that a coordinator introduced admits this Mac only for a lease that
/// the coordinator placed, so it is no candidate.
///
/// The command tries the next candidate when a candidate cannot be reached or refuses the
/// request. If no candidate takes the request, the command fails with the error from the host that
/// it left.
///
/// The command also starts a fallback when the host that queued its request stays away for the
/// whole reconnect time. See ``LeaseCommand/queueReconnectTimeout``. If a fallback brought the
/// request to that host, the command continues with the candidates that the fallback has not
/// tried.
struct LeaseFallback {
    /// The error from the host that the command left.
    let unreachable: CommandError

    /// The candidates that the command has not tried yet, in order.
    private(set) var remaining: [TrustedHost]

    /// Starts a fallback after the connection to the host in `--pool` failed.
    ///
    /// - Parameters:
    ///   - error: The error of the connection.
    ///   - selection: The host in `--pool`.
    ///   - directory: This Mac's data directory.
    /// - Throws: `error` itself when `--pool` names no host or the error does not say that the
    ///   host cannot be reached. Throws ``CommandError/pool(_:)`` when the paired hosts cannot be
    ///   read.
    init(after error: CommandError, leaving selection: HostSelection, in directory: PoolDirectory)
        throws(CommandError) {
        guard Self.isUnreachable(error) else {
            throw error
        }
        try self.init(afterWaiting: error, leaving: selection, in: directory)
    }

    /// Starts a fallback after the command stopped reconnecting to the host that queued the
    /// request.
    ///
    /// Every error counts, because the host stayed away for the whole reconnect time.
    ///
    /// - Parameters:
    ///   - error: The error of the last reconnect.
    ///   - selection: The host that queued the request.
    ///   - directory: This Mac's data directory.
    /// - Throws: `error` itself when `--pool` names no host. Throws ``CommandError/pool(_:)`` when
    ///   the paired hosts cannot be read.
    init(afterWaiting error: CommandError, leaving selection: HostSelection, in directory: PoolDirectory)
        throws(CommandError) {
        guard let name = selection.host else {
            throw error
        }
        let hosts = try pool { () throws(PoolError) in try TrustedHost.paired(in: directory) }
        let left = try pool { () throws(PoolError) in try TrustedHost.named(name, in: directory) }
        unreachable = error
        remaining = hosts.filter { $0.introducedBy == nil && $0.key != left.key }
    }

    /// Reports whether an error says that a host cannot be reached.
    ///
    /// - Parameter error: The error of a connection to a paired host.
    /// - Returns: Whether the connection or its handshake failed. A host that answered and refused
    ///   this Mac does not count.
    static func isUnreachable(_ error: CommandError) -> Bool {
        if case .pool(.connection) = error {
            return true
        }
        return false
    }

    /// Connects to the next candidate that answers and selects it.
    ///
    /// The call prints `fallback host=` with the candidate's short key, and a warning for each
    /// candidate that it cannot reach.
    ///
    /// - Parameters:
    ///   - selection: The selection that the call points at the candidate.
    ///   - directory: This Mac's data directory.
    /// - Returns: The connection to the candidate.
    /// - Throws: ``unreachable`` when no candidate is left.
    mutating func connectNext(
        selecting selection: inout HostSelection,
        in directory: PoolDirectory,
    ) async throws(CommandError) -> MessageChannel {
        while !remaining.isEmpty {
            let host = remaining.removeFirst()
            var candidate = selection
            candidate.host = host.key.shortKey
            do throws(CommandError) {
                let channel = try await candidate.connect(in: directory)
                selection = candidate
                Report.line("fallback host=\(host.key.shortKey)")
                return channel
            } catch {
                Report.warning("The host \(host.key.shortKey) cannot take the lease: \(error)")
            }
        }
        throw unreachable
    }
}
