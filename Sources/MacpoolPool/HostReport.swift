import Foundation

/// A numeric address and a TCP port on which a host listens for paired Macs.
public struct HostAddress: Codable, Sendable, Equatable, CustomStringConvertible {
    /// The numeric address, without brackets.
    public var address: String

    /// The port.
    public var port: UInt16

    /// Creates an address and a port.
    ///
    /// - Parameters:
    ///   - address: The numeric address, without brackets.
    ///   - port: The port.
    public init(address: String, port: UInt16) {
        self.address = address
        self.port = port
    }

    /// The address and the port, with an IPv6 address in brackets.
    public var description: String {
        address.contains(":") ? "[\(address)]:\(port)" : "\(address):\(port)"
    }
}

/// The state that a host sends to its coordinator in ``PoolRequest/report(_:)``.
///
/// The host computes ``available`` itself. The coordinator places a lease only on a host whose
/// last report has an available slot and offers the requested source.
public struct HostReport: Codable, Sendable, Equatable {
    /// The most sources that one report may name.
    public static let maximumSources = 64

    /// The most addresses that one report may name, with ``address`` among them.
    public static let maximumAddresses = 8

    /// The address of the host's first listener, which clients of the coordinator connect to.
    public var address: String

    /// The port of the host's first listener.
    public var port: UInt16

    /// The addresses of the host's other listeners, in the order of the host's settings.
    ///
    /// A report from an older build has none.
    public var otherAddresses: [HostAddress]

    /// The number of VMs that the host runs at once.
    public var slots: Int

    /// The number of leases that hold a slot.
    public var leases: Int

    /// The number of requests that wait in the host's own queue.
    public var queued: Int

    /// The number of leases that the host can start now for the coordinator, 0 or more.
    public var available: Int

    /// The names of the sources that the host offers to paired Macs, in ascending order.
    public var sources: [String]

    /// Creates a report.
    ///
    /// - Parameters:
    ///   - address: The address of the host's first listener.
    ///   - port: The port of the host's first listener.
    ///   - otherAddresses: The addresses of the host's other listeners.
    ///   - slots: The number of VMs that the host runs at once.
    ///   - leases: The number of leases that hold a slot.
    ///   - queued: The number of requests in the host's own queue.
    ///   - available: The number of leases that the host can start now for the coordinator.
    ///   - sources: The names of the offered sources.
    public init(
        address: String,
        port: UInt16,
        otherAddresses: [HostAddress] = [],
        slots: Int,
        leases: Int,
        queued: Int,
        available: Int,
        sources: [String],
    ) {
        self.address = address
        self.port = port
        self.otherAddresses = otherAddresses
        self.slots = slots
        self.leases = leases
        self.queued = queued
        self.available = available
        self.sources = sources
    }

    /// The addresses of all the host's listeners, with ``address`` and ``port`` first.
    public var addresses: [HostAddress] {
        [HostAddress(address: address, port: port)] + otherAddresses
    }

    /// Checks that the coordinator can use the report.
    ///
    /// - Throws: ``PoolError/invalidRequest(reason:)`` when an address cannot be part of a pairing
    ///   code, a port is 0, the report names more than ``maximumAddresses`` addresses, a count is
    ///   below 0, more leases are available than the host has slots, or a source name is not valid
    ///   or repeats.
    public func validate() throws(PoolError) {
        guard addresses.allSatisfy({ PairingCode.isValidAddress($0.address) && $0.port > 0 }) else {
            throw .invalidRequest(reason: "the report names no usable address and port of the host's listener")
        }
        guard addresses.count <= Self.maximumAddresses else {
            throw .invalidRequest(reason: "a report names at most \(Self.maximumAddresses) addresses")
        }
        guard slots >= 0, leases >= 0, queued >= 0, (0 ... slots).contains(available) else {
            throw .invalidRequest(reason: "the report's counts of slots and leases do not fit together")
        }
        guard sources.count <= Self.maximumSources, Set(sources).count == sources.count else {
            throw .invalidRequest(reason: "a report names at most \(Self.maximumSources) sources, each once")
        }
        guard sources.allSatisfy(Self.isValidSourceName) else {
            throw .invalidRequest(reason: "a source name in the report is not valid")
        }
    }

    /// Reports whether a name can name an offered source.
    ///
    /// - Parameter name: The name.
    /// - Returns: Whether the name is a valid name for a Mac and has no slash.
    public static func isValidSourceName(_ name: String) -> Bool {
        PairedMac.isValidName(name) && !name.utf8.contains(UInt8(ascii: "/"))
    }

    /// Decodes a report and treats a missing `other_addresses` key as no other addresses.
    ///
    /// - Parameter decoder: The decoder.
    /// - Throws: `DecodingError` when a key is missing or holds a value of the wrong type.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        address = try container.decode(String.self, forKey: .address)
        port = try container.decode(UInt16.self, forKey: .port)
        otherAddresses = try container.decodeIfPresent([HostAddress].self, forKey: .otherAddresses) ?? []
        slots = try container.decode(Int.self, forKey: .slots)
        leases = try container.decode(Int.self, forKey: .leases)
        queued = try container.decode(Int.self, forKey: .queued)
        available = try container.decode(Int.self, forKey: .available)
        sources = try container.decode([String].self, forKey: .sources)
    }

    /// The JSON keys of the report.
    private enum CodingKeys: String, CodingKey {
        /// The `address` key.
        case address
        /// The `port` key.
        case port
        /// The `other_addresses` key.
        case otherAddresses = "other_addresses"
        /// The `slots` key.
        case slots
        /// The `leases` key.
        case leases
        /// The `queued` key.
        case queued
        /// The `available` key.
        case available
        /// The `sources` key.
        case sources
    }
}

/// A host that reports to the coordinator, as clients of the coordinator see it.
public struct HostSummary: Codable, Sendable, Equatable {
    /// The name that the host gave for itself when it paired with the coordinator.
    ///
    /// Names are not unique. Show the key's ``KeyFingerprint/shortKey`` next to it.
    public var name: String

    /// The fingerprint of the host's key.
    public var key: KeyFingerprint

    /// The host's last report.
    public var report: HostReport

    /// The seconds since the coordinator received the report.
    public var reportAge: Int

    /// Creates a summary.
    ///
    /// - Parameters:
    ///   - name: The host's name.
    ///   - key: The fingerprint of the host's key.
    ///   - report: The host's last report.
    ///   - reportAge: The seconds since the coordinator received the report.
    public init(name: String, key: KeyFingerprint, report: HostReport, reportAge: Int) {
        self.name = name
        self.key = key
        self.report = report
        self.reportAge = reportAge
    }

    /// The JSON keys of the summary.
    private enum CodingKeys: String, CodingKey {
        /// The `name` key.
        case name
        /// The `key` key.
        case key
        /// The `report` key.
        case report
        /// The `report_age` key.
        case reportAge = "report_age"
    }
}

/// A lease that a coordinator places on a host.
///
/// The host keeps the grant for 60 seconds. While it keeps the grant, the client that the grant
/// names may connect to the host and request one lease of the source. The host admits the client
/// without a record in its list of paired clients, because the host trusts its coordinator.
public struct HostGrant: Codable, Sendable, Equatable {
    /// The number by which the coordinator matches the host's answer to the grant.
    public var ticket: UInt64

    /// The fingerprint of the client's key.
    public var client: KeyFingerprint

    /// The client's name in the coordinator's list of paired clients.
    public var name: String

    /// The name of the offered source that the client leases.
    public var source: String

    /// The highest priority that the client may ask for in its request to the host.
    public var priority: Int

    /// Creates a grant.
    ///
    /// - Parameters:
    ///   - ticket: The number that matches the host's answer.
    ///   - client: The fingerprint of the client's key.
    ///   - name: The client's name.
    ///   - source: The name of the offered source.
    ///   - priority: The highest priority that the client may ask for.
    public init(ticket: UInt64, client: KeyFingerprint, name: String, source: String, priority: Int) {
        self.ticket = ticket
        self.client = client
        self.name = name
        self.source = source
        self.priority = priority
    }
}

/// The host that accepted a lease that a coordinator placed, as the coordinator's client sees it.
///
/// The client connects to the host at one of ``candidates`` and requires the host to present
/// ``key``. ``TrustedHost/introduce(_:by:in:)`` records the host in the client's list of paired
/// hosts with the address of one candidate.
public struct PlacedHost: Codable, Sendable, Equatable {
    /// The name that the host gave for itself when it paired with the coordinator.
    public var name: String

    /// The fingerprint of the host's key.
    public var key: KeyFingerprint

    /// The address of the host's first listener.
    public var address: String

    /// The port of the host's first listener.
    public var port: UInt16

    /// The addresses of the host's other listeners, in the order of its report.
    ///
    /// A coordinator from an older build sends none.
    public var otherAddresses: [HostAddress]

    /// Creates a placed host.
    ///
    /// - Parameters:
    ///   - name: The host's name.
    ///   - key: The fingerprint of the host's key.
    ///   - address: The address of the host's first listener.
    ///   - port: The port of the host's first listener.
    ///   - otherAddresses: The addresses of the host's other listeners.
    public init(name: String, key: KeyFingerprint, address: String, port: UInt16, otherAddresses: [HostAddress] = []) {
        self.name = name
        self.key = key
        self.address = address
        self.port = port
        self.otherAddresses = otherAddresses
    }

    /// The host at each of its addresses in turn, starting with ``address``.
    ///
    /// Each element names one address and has no other addresses.
    public var candidates: [PlacedHost] {
        ([HostAddress(address: address, port: port)] + otherAddresses).map {
            PlacedHost(name: name, key: key, address: $0.address, port: $0.port)
        }
    }

    /// Decodes a placed host and treats a missing `other_addresses` key as no other addresses.
    ///
    /// - Parameter decoder: The decoder.
    /// - Throws: `DecodingError` when a key is missing or holds a value of the wrong type.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        key = try container.decode(KeyFingerprint.self, forKey: .key)
        address = try container.decode(String.self, forKey: .address)
        port = try container.decode(UInt16.self, forKey: .port)
        otherAddresses = try container.decodeIfPresent([HostAddress].self, forKey: .otherAddresses) ?? []
    }

    /// The JSON keys of the placed host.
    private enum CodingKeys: String, CodingKey {
        /// The `name` key.
        case name
        /// The `key` key.
        case key
        /// The `address` key.
        case address
        /// The `port` key.
        case port
        /// The `other_addresses` key.
        case otherAddresses = "other_addresses"
    }
}
