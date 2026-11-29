import Foundation
@testable import MacpoolPool
import Testing

/// Tests of the order and the choices of the coordinator's queue of placements.
struct PlacementQueueTests {
    /// The time at which the tests' grants expire.
    private static let deadline = SuspendingClock().now + .seconds(5)

    /// Creates a request for the source `base`.
    ///
    /// - Parameters:
    ///   - client: The connection's number.
    ///   - priority: The request's priority.
    ///   - requestID: The identifier that names the request when the Mac sends it again.
    /// - Returns: The request.
    private static func request(_ client: UInt64, priority: Int = 0, requestID: UUID? = nil) -> PlacementQueue.Request {
        PlacementQueue.Request(
            client: ClientID(value: client),
            key: randomKey(),
            name: "mac\(client)",
            terms: LeaseTerms(source: "base", timeToLive: 60, priority: priority, requestID: requestID),
            since: Date(timeIntervalSince1970: 1_800_000_000),
        )
    }

    /// Creates a host that offers `base`.
    ///
    /// - Parameters:
    ///   - key: The host's key, or `nil` for the coordinator's own daemon.
    ///   - available: The host's free slots.
    /// - Returns: The candidate.
    private static func host(_ key: KeyFingerprint?, available: Int) -> PlacementQueue.Candidate {
        PlacementQueue.Candidate(key: key, available: available, sources: ["base"])
    }

    /// Orders requests by priority and then by arrival.
    @Test func ordersByPriority() {
        var queue = PlacementQueue()
        #expect(queue.enqueue(Self.request(1)) == 1)
        #expect(queue.enqueue(Self.request(2)) == 2)
        #expect(queue.enqueue(Self.request(3, priority: 1)) == 1)
        #expect(queue.requests.map(\.client?.value) == [3, 1, 2])
        #expect(queue.waitingPosition(of: ClientID(value: 2)) == 3)
    }

    /// Chooses the host with the most free slots, prefers its own daemon on a tie, and takes one
    /// slot per choice.
    @Test func choosesTheMostFreeSlots() {
        var queue = PlacementQueue()
        let first = Self.request(1)
        let second = Self.request(2)
        let third = Self.request(3)
        for request in [first, second, third] {
            queue.enqueue(request)
        }
        let mini = randomKey()
        let placements = queue.place(
            on: [Self.host(nil, available: 1), Self.host(mini, available: 2)],
            until: Self.deadline,
        )
        #expect(placements == [
            .remote(HostGrant(ticket: 1, client: first.key, name: "mac1", source: "base", priority: 0), host: mini),
            .local(second),
            .remote(HostGrant(ticket: 2, client: third.key, name: "mac3", source: "base", priority: 0), host: mini),
        ])
        #expect(queue.requests.map(\.grant?.ticket) == [1, 2])
    }

    /// Skips hosts without the source or a free slot and leaves the request waiting.
    @Test func waitsWithoutACandidate() {
        var queue = PlacementQueue()
        queue.enqueue(Self.request(1))
        let other = PlacementQueue.Candidate(key: randomKey(), available: 3, sources: ["other"])
        #expect(queue.place(on: [other, Self.host(randomKey(), available: 0)], until: Self.deadline).isEmpty)
        #expect(queue.waitingPosition(of: ClientID(value: 1)) == 1)
    }

    /// Offers a declined request to the same host only after the host reported again.
    @Test func skipsAHostThatDeclinedUntilItReports() {
        var queue = PlacementQueue()
        let request = Self.request(1)
        queue.enqueue(request)
        let mini = randomKey()
        _ = queue.place(on: [Self.host(mini, available: 1)], until: Self.deadline)
        #expect(queue.answer(ticket: 1, from: randomKey(), isAccepted: true) == .unknown)
        guard case .declined = queue.answer(ticket: 1, from: mini, isAccepted: false) else {
            Issue.record("the host's answer did not decline the request")
            return
        }
        #expect(queue.place(on: [Self.host(mini, available: 1)], until: Self.deadline).isEmpty)
        queue.hostReported(mini)
        let placements = queue.place(on: [Self.host(mini, available: 1)], until: Self.deadline)
        #expect(placements.count == 1)
        guard case let .accepted(accepted) = queue.answer(ticket: 2, from: mini, isAccepted: true) else {
            Issue.record("the host's answer did not accept the request")
            return
        }
        #expect(accepted.key == request.key)
        #expect(queue.requests.isEmpty)
    }

    /// Withdraws expired grants and the grants of a host that left, and removes the requests of
    /// a closed connection that have no identifier.
    @Test func withdrawsGrants() {
        var queue = PlacementQueue()
        queue.enqueue(Self.request(1))
        queue.enqueue(Self.request(2))
        let mini = randomKey()
        let hub = randomKey()
        _ = queue.place(on: [Self.host(mini, available: 1), Self.host(hub, available: 1)], until: Self.deadline)
        #expect(queue.expireGrants(at: Self.deadline - .seconds(1)).isEmpty)
        #expect(queue.expireGrants(at: Self.deadline).count == 2)
        #expect(queue.requests.allSatisfy { $0.grant == nil && $0.declinedBy.count == 1 })

        queue.hostReported(mini)
        queue.hostReported(hub)
        _ = queue.place(on: [Self.host(mini, available: 2)], until: Self.deadline)
        #expect(queue.hostLeft(mini).count == 2)
        #expect(queue.requests.allSatisfy { $0.grant == nil && $0.declinedBy.isEmpty })
        #expect(queue.count(of: queue.requests[0].key) == 1)
        queue.disconnect(ClientID(value: 1), at: Self.deadline)
        #expect(queue.requests.map(\.client?.value) == [2])
    }

    /// Keeps the place of a request whose connection closed, sends it no grant while its Mac is
    /// away, and gives it to the Mac's next connection.
    @Test func keepsTheRequestOfAMacThatLeft() {
        var queue = PlacementQueue()
        let away = Self.request(1, requestID: UUID())
        queue.enqueue(away)
        queue.enqueue(Self.request(2))
        let mini = randomKey()
        _ = queue.place(on: [Self.host(mini, available: 1)], until: Self.deadline)
        #expect(queue.requests[0].grant != nil)

        let left = SuspendingClock().now
        queue.disconnect(ClientID(value: 1), at: left)
        #expect(queue.requests.map(\.presence) == [.away(since: left), .connected(ClientID(value: 2))])
        #expect(queue.requests[0].grant == nil)
        #expect(queue.answer(ticket: 1, from: mini, isAccepted: true) == .unknown)
        let placements = queue.place(on: [Self.host(mini, available: 2)], until: Self.deadline)
        #expect(placements.map(\.grantedClient) == [queue.requests[1].key])

        let stranger = queue.takeOver(away.terms.requestID, from: randomKey(), by: ClientID(value: 3))
        let unnamed = queue.takeOver(nil, from: away.key, by: ClientID(value: 3))
        let returned = queue.takeOver(away.terms.requestID, from: away.key, by: ClientID(value: 3))
        #expect(!stranger && !unnamed && returned)
        #expect(queue.waitingPosition(of: ClientID(value: 3)) == 1)
    }

    /// Removes a request whose Mac stayed away for the limit.
    @Test func removesAbandonedRequests() {
        var queue = PlacementQueue()
        queue.enqueue(Self.request(1, requestID: UUID()))
        let left = SuspendingClock().now
        queue.disconnect(ClientID(value: 1), at: left)
        #expect(queue.removeAbandoned(at: left + PlacementQueue.awayLimit - .seconds(1)).isEmpty)
        #expect(queue.removeAbandoned(at: left + PlacementQueue.awayLimit).count == 1)
        #expect(queue.requests.isEmpty)
    }

    /// Stores only requests with an identifier and restores them with their Macs away.
    @Test func restoresStoredRequests() {
        var queue = PlacementQueue()
        let kept = Self.request(1, requestID: UUID())
        queue.enqueue(kept)
        queue.enqueue(Self.request(2))
        let stored = PlacementQueue.StoredRequest(key: kept.key, name: kept.name, terms: kept.terms, since: kept.since)
        #expect(queue.stored == [stored])

        let started = SuspendingClock().now
        var restored = PlacementQueue(restoring: queue.stored, at: started)
        #expect(restored.requests.map(\.presence) == [.away(since: started)])
        #expect(restored.holds(kept.terms.requestID, of: kept.key))
        let placements = restored.place(on: [Self.host(randomKey(), available: 1)], until: Self.deadline)
        #expect(placements.isEmpty)
    }
}

/// The Mac of a placement as the tests compare it.
private extension PlacementQueue.Placement {
    /// The Mac that a grant names, or `nil` for a request that the coordinator serves itself.
    var grantedClient: KeyFingerprint? {
        guard case let .remote(grant, _) = self else {
            return nil
        }
        return grant.client
    }
}
