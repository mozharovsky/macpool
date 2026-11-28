import Foundation
import MacpoolPool

/// The removal of placed host records that no longer serve this Mac.
///
/// A coordinator's placement adds the host to this Mac's list of paired hosts. When the host holds
/// no lease or request of this Mac anymore, `macpool lease --pool` and `macpool release --pool`
/// remove the record. The sweep runs in these commands because a Mac that only leases from other
/// Macs runs no daemon, and only these commands add or use such records.
///
/// The sweep checks the records whose latest placement is at least ``minimumAge`` old, all at
/// once. It keeps a host that cannot be reached, because the host may only sleep. See
/// `PoolClient.holdsNothing(on:directory:timeout:)`.
enum IdleHostSweep {
    /// The age of a placement below which its record stays, in seconds.
    ///
    /// A host admits this Mac for 60 seconds after it accepts a placement. The lease request
    /// follows within that time, so a younger record may belong to a lease that is starting.
    static let minimumAge: TimeInterval = 300

    /// The longest wait for each step of a host's check.
    static let timeout = Duration.seconds(3)

    /// Returns the records that the sweep checks.
    ///
    /// - Parameters:
    ///   - directory: This Mac's data directory.
    ///   - now: The current time.
    /// - Returns: The records of placed hosts whose latest placement is at least ``minimumAge``
    ///   old, in list order.
    /// - Throws: The errors of `TrustedHost.paired(in:)`.
    static func candidates(in directory: PoolDirectory, now: Date) throws(PoolError) -> [TrustedHost] {
        try TrustedHost.paired(in: directory).filter {
            $0.introducedBy != nil && now.timeIntervalSince($0.pairedAt) >= minimumAge
        }
    }

    /// Checks the candidates and returns those that hold nothing of this Mac.
    ///
    /// - Parameters:
    ///   - directory: This Mac's data directory.
    ///   - now: The current time.
    /// - Returns: The idle records as the call read them. A list that cannot be read has none.
    static func idleHosts(in directory: PoolDirectory, now: Date = Date()) async -> [TrustedHost] {
        guard let candidates = try? candidates(in: directory, now: now), !candidates.isEmpty else {
            return []
        }
        return await withTaskGroup(of: TrustedHost?.self) { group in
            for host in candidates {
                group.addTask {
                    await PoolClient.holdsNothing(on: host, directory: directory, timeout: timeout) ? host : nil
                }
            }
            var idle: [TrustedHost] = []
            for await host in group {
                if let host {
                    idle.append(host)
                }
            }
            return idle
        }
    }

    /// Removes idle records that the list still holds unchanged.
    ///
    /// A failure prints a warning, because the command's own work succeeded.
    ///
    /// - Parameters:
    ///   - hosts: The records from ``idleHosts(in:now:)``.
    ///   - directory: This Mac's data directory.
    static func forget(_ hosts: [TrustedHost], in directory: PoolDirectory) {
        guard !hosts.isEmpty else {
            return
        }
        do throws(PoolError) {
            try TrustedHost.forget(hosts, in: directory)
        } catch {
            Report.warning("The placed hosts that hold nothing of this Mac stay in its list: \(error)")
        }
    }
}
