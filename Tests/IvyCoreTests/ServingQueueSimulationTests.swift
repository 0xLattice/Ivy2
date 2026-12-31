import Foundation
import XCTest
@testable import IvyCore
@testable import IvySimulation
import Tally

/// One server and several clients, each its own identity. Reads on the
/// server are held until released, so a test decides when a slot frees.
private struct ServingFixture {
    let sim = Simulation()
    let server: Simulation.Node
    let clients: [Simulation.Node]

    init(
        clients count: Int,
        maxConcurrentContentRequests: Int = 64,
        servingBytesPerSecond: Double = 0,
        maxInFlightVolumeBytes: Int = IvyConfig.defaultMaxInFlightVolumeBytes
    ) {
        // Deadlines are out of the way here: they have their own tests.
        server = sim.node(
            requestTimeout: .seconds(3_600),
            maxConcurrentContentRequests: maxConcurrentContentRequests,
            servingBytesPerSecond: servingBytesPerSecond,
            maxInFlightVolumeBytes: maxInFlightVolumeBytes)
        // Clients send freely so these tests observe the server's queue.
        var clients: [Simulation.Node] = []
        for _ in 0..<count {
            let client = sim.node(
                requestTimeout: .seconds(3_600), maxOutstandingVolumeRequestsPerPeer: 1_000)
            sim.connect(client, server)
            clients.append(client)
        }
        self.clients = clients
        server.stallsStorage = true
    }

    func fetch(_ client: Int, _ root: String) -> RequestID {
        server.volumes[root] = [ContentEntry(cid: root, data: Data("\(root) bytes".utf8))]
        let request = sim.fetchVolume(root, from: server, on: clients[client])
        sim.runHoldingReads(server)
        return request
    }

    func served(_ request: RequestID, _ client: Int, _ root: String) -> Bool {
        sim.volume(request, on: clients[client])?.entries == [root: Data("\(root) bytes".utf8)]
    }

    var waiting: Int { server.core.diagnostics.servingRequestsWaiting }

    /// Weights `roots` as one account on the server.
    func share(_ name: String, weight: Double, _ roots: [String]) {
        sim.send(.command(.setServingShare(name: name, weight: weight, roots: roots)), to: server)
    }

    /// The application asks for a turn to serve `root` itself.
    func turn(_ root: String, requester: String = "visitor") -> RequestID {
        let request = sim.request(.takeServingTurn(rootCID: root, requester: requester), on: server)
        sim.runHoldingReads(server)
        return request
    }

    func finish(_ turn: RequestID, bytes: Int) {
        sim.send(.command(.finishServingTurn(turn, bytes: bytes)), to: server)
        sim.runHoldingReads(server)
    }

    /// Frees one slot at a time until nothing waits; the roots in the order served.
    func drain() -> [String] {
        let before = server.volumeReads.count
        for _ in 0..<1_000 where waiting > 0 { sim.releaseNextRead(server) }
        open()
        return Array(server.volumeReads.dropFirst(before))
    }

    /// Stops holding reads and runs until every client has its answers.
    func open() {
        sim.releaseStorage(server)
        sim.run(for: .seconds(5))
    }
}

private let gib = 1_073_741_824.0

final class ServingQueueSimulationTests: XCTestCase {
    // without pressure, requests are served at once and never queue
    func testNoPressureNoQueue() {
        let fixture = ServingFixture(clients: 2)
        fixture.server.stallsStorage = false
        let fetches = (0..<4).map { fixture.fetch($0 % 2, "root-\($0)") }
        fixture.open()
        for (index, fetch) in fetches.enumerated() {
            XCTAssertTrue(fixture.served(fetch, index % 2, "root-\(index)"))
        }
        // No request ever became a ticket.
        XCTAssertEqual(fixture.server.core.nextServingTicketArrival, 0)
        XCTAssertServingIdle(fixture.server)
    }

    // one peer alone can occupy every slot, and its next request waits
    func testOnePeerTakesEverySlot() {
        let fixture = ServingFixture(clients: 1, maxConcurrentContentRequests: 4)
        let active = (0..<4).map { fixture.fetch(0, "active-\($0)") }
        XCTAssertEqual(fixture.server.core.servingContentRequests.count, 4)
        XCTAssertEqual(fixture.waiting, 0)
        let fifth = fixture.fetch(0, "fifth")
        XCTAssertEqual(fixture.waiting, 1)
        XCTAssertEqual(fixture.server.core.diagnostics.servingSlotsHeld, 4)
        fixture.open()
        for (index, fetch) in active.enumerated() {
            XCTAssertTrue(fixture.served(fetch, 0, "active-\(index)"))
        }
        XCTAssertTrue(fixture.served(fifth, 0, "fifth"))
        XCTAssertServingIdle(fixture.server)
    }

    // with every slot busy, a peer's 200 requests all wait and all are served: none is refused
    func testOverflowWaitsNeverRefused() {
        let fixture = ServingFixture(clients: 1, maxConcurrentContentRequests: 2)
        let fetches = (0..<200).map { index -> RequestID in
            fixture.server.volumes["root-\(index)"] =
                [ContentEntry(cid: "root-\(index)", data: Data("root-\(index) bytes".utf8))]
            return fixture.sim.fetchVolume("root-\(index)", from: fixture.server, on: fixture.clients[0])
        }
        fixture.sim.runHoldingReads(fixture.server)
        XCTAssertEqual(fixture.server.volumeReads.count, 2)
        XCTAssertEqual(fixture.waiting, 198)
        fixture.open()
        for (index, fetch) in fetches.enumerated() {
            XCTAssertTrue(fixture.served(fetch, 0, "root-\(index)"), "root-\(index)")
        }
        XCTAssertEqual(fixture.server.volumeReads, (0..<200).map { "root-\($0)" })
        XCTAssertServingIdle(fixture.server)
    }

    // under pressure, the peer that served us the most verified content goes first
    func testHelpfulPeerFirst() {
        let fixture = ServingFixture(clients: 3, maxConcurrentContentRequests: 1)
        // Client 2 has served this node verified content; client 1 has not.
        fixture.server.ledger.setServingPriority(2 * gib, for: fixture.clients[2].peer)
        let holder = fixture.fetch(0, "holder")
        XCTAssertEqual(fixture.server.volumeReads, ["holder"])
        let stranger = fixture.fetch(1, "stranger")
        XCTAssertEqual(fixture.waiting, 1)
        let helpful = fixture.fetch(2, "helpful")
        XCTAssertEqual(fixture.waiting, 2)

        fixture.sim.releaseNextRead(fixture.server)
        XCTAssertEqual(fixture.server.volumeReads, ["holder", "helpful"])
        fixture.sim.releaseNextRead(fixture.server)
        XCTAssertEqual(fixture.server.volumeReads, ["holder", "helpful", "stranger"])
        fixture.open()
        XCTAssertTrue(fixture.served(holder, 0, "holder"))
        XCTAssertTrue(fixture.served(helpful, 2, "helpful"))
        XCTAssertTrue(fixture.served(stranger, 1, "stranger"))
        XCTAssertServingIdle(fixture.server)
    }

    // every served request debits the peer's standing by its archive bytes, contended or not
    func testServedRequestsDebitStanding() throws {
        let fixture = ServingFixture(clients: 2, maxConcurrentContentRequests: 1)
        for client in fixture.clients { fixture.server.ledger.setStanding(1_000_000, for: client.peer) }
        let holder = fixture.fetch(0, "holder")
        let waiter = fixture.fetch(1, "waiter")
        XCTAssertEqual(fixture.waiting, 1)
        fixture.open()
        XCTAssertTrue(fixture.served(holder, 0, "holder"))
        XCTAssertTrue(fixture.served(waiter, 1, "waiter"))

        func archiveBytes(_ cid: String) throws -> Int {
            try XCTUnwrap(VolumeArchive.encode(
                entries: [ContentEntry(cid: cid, data: Data("\(cid) bytes".utf8))], rootCID: cid)).data.count
        }
        XCTAssertEqual(fixture.server.ledger.standing(for: fixture.clients[0].peer), 1_000_000 - (try archiveBytes("holder")))
        XCTAssertEqual(fixture.server.ledger.standing(for: fixture.clients[1].peer), 1_000_000 - (try archiveBytes("waiter")))
        XCTAssertServingIdle(fixture.server)
    }

    // under pressure, a peer with standing goes before one without
    func testPeerWithStandingFirst() {
        let fixture = ServingFixture(clients: 3, maxConcurrentContentRequests: 1)
        fixture.server.ledger.setStanding(Int(1.5 * gib), for: fixture.clients[2].peer)
        let holder = fixture.fetch(0, "holder")
        let stranger = fixture.fetch(1, "stranger")
        let payer = fixture.fetch(2, "payer")
        XCTAssertEqual(fixture.waiting, 2)

        fixture.sim.releaseNextRead(fixture.server)
        XCTAssertEqual(fixture.server.volumeReads, ["holder", "payer"])
        fixture.open()
        XCTAssertEqual(fixture.server.volumeReads, ["holder", "payer", "stranger"])
        XCTAssertTrue(fixture.served(holder, 0, "holder"))
        XCTAssertTrue(fixture.served(payer, 2, "payer"))
        XCTAssertTrue(fixture.served(stranger, 1, "stranger"))
        XCTAssertLessThan(fixture.server.ledger.standing(for: fixture.clients[2].peer), Int(1.5 * gib))
        XCTAssertServingIdle(fixture.server)
    }

    // among equally helpful peers, the oldest waiter goes first
    func testEqualPriorityIsFIFO() {
        let fixture = ServingFixture(clients: 3, maxConcurrentContentRequests: 1)
        let holder = fixture.fetch(0, "holder")
        XCTAssertEqual(fixture.server.volumeReads, ["holder"])
        let older = fixture.fetch(1, "older")
        XCTAssertEqual(fixture.waiting, 1)
        let newer = fixture.fetch(2, "newer")
        XCTAssertEqual(fixture.waiting, 2)
        fixture.sim.releaseNextRead(fixture.server)
        XCTAssertEqual(fixture.server.volumeReads, ["holder", "older"])
        fixture.open()
        XCTAssertTrue(fixture.served(holder, 0, "holder"))
        XCTAssertTrue(fixture.served(older, 1, "older"))
        XCTAssertTrue(fixture.served(newer, 2, "newer"))
        XCTAssertEqual(fixture.server.volumeReads, ["holder", "older", "newer"])
    }

    // The tie goes to the older request whichever peer sorts first.
    func testEqualPriorityIsFIFOWhicheverPeerAskedFirst() {
        for order in [[1, 2], [2, 1]] {
            let fixture = ServingFixture(clients: 3, maxConcurrentContentRequests: 1)
            _ = fixture.fetch(0, "holder")
            _ = fixture.fetch(order[0], "older")
            _ = fixture.fetch(order[1], "newer")
            XCTAssertEqual(fixture.waiting, 2)
            fixture.open()
            XCTAssertEqual(fixture.server.volumeReads, ["holder", "older", "newer"])
        }
    }

    // a peer's waiting requests are withdrawn when it disconnects
    func testWaiterWithdrawnOnDisconnect() {
        let fixture = ServingFixture(clients: 2, maxConcurrentContentRequests: 1)
        let holder = fixture.fetch(0, "holder")
        XCTAssertEqual(fixture.server.volumeReads, ["holder"])
        let leaver = (0..<20).map { fixture.fetch(1, "leaver-\($0)") }
        XCTAssertEqual(fixture.waiting, 20)
        fixture.sim.stop(fixture.clients[1])
        fixture.sim.runHoldingReads(fixture.server)
        XCTAssertEqual(fixture.waiting, 0)
        fixture.open()
        XCTAssertTrue(fixture.served(holder, 0, "holder"))
        for fetch in leaver {
            XCTAssertEqual(fixture.sim.volume(fetch, on: fixture.clients[1]), .empty)
        }
        XCTAssertEqual(fixture.server.volumeAuthorizations, ["holder"])
        XCTAssertEqual(fixture.server.volumeReads, ["holder"])
        XCTAssertServingIdle(fixture.server)
    }

    // stopping the server refuses every waiting request
    func testStopRefusesWaiters() {
        let fixture = ServingFixture(clients: 2, maxConcurrentContentRequests: 1)
        _ = fixture.fetch(0, "holder")
        XCTAssertEqual(fixture.server.volumeReads, ["holder"])
        let waiter = fixture.fetch(1, "waiter")
        XCTAssertEqual(fixture.waiting, 1)
        fixture.sim.stop(fixture.server)
        XCTAssertEqual(fixture.waiting, 0)
        fixture.open()
        XCTAssertEqual(fixture.sim.volume(waiter, on: fixture.clients[1]), .empty)
        // The waiting request never reached storage.
        XCTAssertEqual(fixture.server.volumeAuthorizations, ["holder"])
        XCTAssertServingIdle(fixture.server)
    }

    // Volume reads waiting for capacity go first come, first served, whatever the credit
    func testReadQueueIsFIFO() {
        // Slots to spare; room for exactly one worst-case read at a time.
        let fixture = ServingFixture(clients: 3, maxInFlightVolumeBytes: MessageLimits.maxVolumeArchiveBytes)
        fixture.server.ledger.setServingPriority(1_000_000, for: fixture.clients[2].peer)
        let holder = fixture.fetch(0, "holder")
        XCTAssertEqual(fixture.server.volumeReads, ["holder"])
        let stranger = fixture.fetch(1, "stranger")
        XCTAssertEqual(fixture.server.core.diagnostics.servingVolumeReadsWaiting, 1)
        let helpful = fixture.fetch(2, "helpful")
        XCTAssertEqual(fixture.server.core.diagnostics.servingVolumeReadsWaiting, 2)
        XCTAssertEqual(fixture.waiting, 0)
        XCTAssertEqual(fixture.server.core.diagnostics.servingSlotsHeld, 3)
        fixture.open()
        XCTAssertTrue(fixture.served(holder, 0, "holder"))
        XCTAssertTrue(fixture.served(stranger, 1, "stranger"))
        XCTAssertTrue(fixture.served(helpful, 2, "helpful"))
        XCTAssertEqual(fixture.server.volumeReads, ["holder", "stranger", "helpful"])
        XCTAssertServingIdle(fixture.server)
    }

    // under sustained pressure a newcomer with no credit keeps being served, at the rest's share
    func testNewcomerSyncsUnderSustainedPressure() {
        let fixture = ServingFixture(clients: 3, maxConcurrentContentRequests: 1)
        // 4 GiB of credit weighs 4 against the 1 everyone without credit shares.
        fixture.server.ledger.setServingPriority(4 * gib, for: fixture.clients[1].peer)
        _ = fixture.fetch(0, "holder")
        var fetches: [(RequestID, Int)] = []
        for index in 0..<30 { fetches.append((fixture.fetch(1, "credited-\(index)"), 1)) }
        for index in 0..<3 { fetches.append((fixture.fetch(2, "newcomer-\(index)"), 2)) }
        XCTAssertEqual(fixture.waiting, 33)
        let order = fixture.drain()
        for (fetch, client) in fetches {
            XCTAssertFalse(fixture.sim.volume(fetch, on: fixture.clients[client])?.entries.isEmpty ?? true)
        }
        let newcomerPositions = order.indices.filter { order[$0].hasPrefix("newcomer") }
        XCTAssertEqual(newcomerPositions.count, 3)
        // One Volume for the newcomer to about every four of the credited peer's.
        XCTAssertLessThanOrEqual(newcomerPositions.first ?? .max, 5)
        for (earlier, later) in zip(newcomerPositions, newcomerPositions.dropFirst()) {
            XCTAssertTrue((3...5).contains(later - earlier - 1), "\(newcomerPositions)")
        }
        XCTAssertServingIdle(fixture.server)
    }

    // credited peers re-requesting one at a time cannot starve a newcomer
    func testSequentialCreditedPeersCannotStarveNewcomer() {
        let fixture = ServingFixture(clients: 3, maxConcurrentContentRequests: 1)
        for credited in [0, 1] {
            fixture.server.ledger.setServingPriority(4 * gib, for: fixture.clients[credited].peer)
        }
        // Each credited peer syncs sequentially: the next request only after a reply.
        var current = [0, 1].map { fixture.fetch($0, "c\($0)-0") }
        var next = [1, 1]
        XCTAssertEqual(fixture.waiting, 1)
        let newcomer = fixture.fetch(2, "newcomer")
        XCTAssertEqual(fixture.waiting, 2)

        var grants = 0
        while !fixture.server.volumeReads.contains("newcomer"), grants < 40 {
            let before = fixture.server.volumeReads.count
            fixture.sim.releaseNextRead(fixture.server)
            for credited in [0, 1] where fixture.sim.volume(current[credited], on: fixture.clients[credited]) != nil {
                current[credited] = fixture.fetch(credited, "c\(credited)-\(next[credited])")
                next[credited] += 1
            }
            XCTAssertGreaterThan(fixture.server.volumeReads.count, before)
            grants += 1
        }
        // Two credited peers at weight 4 each against 1: the newcomer is
        // reached within about nine Volumes.
        XCTAssertTrue(fixture.server.volumeReads.contains("newcomer"))
        XCTAssertLessThanOrEqual(grants, 12)
        fixture.open()
        XCTAssertTrue(fixture.served(newcomer, 2, "newcomer"))
    }

    // a peer that goes quiet and comes back has not saved up turns
    func testAnAccountThatStayedAwayGainsNoBacklog() {
        let fixture = ServingFixture(clients: 3, maxConcurrentContentRequests: 1)
        fixture.server.ledger.setServingPriority(gib, for: fixture.clients[1].peer)
        fixture.server.ledger.setServingPriority(gib, for: fixture.clients[2].peer)
        _ = fixture.fetch(0, "holder")
        for index in 0..<10 { _ = fixture.fetch(1, "busy-\(index)") }
        for _ in 0..<6 { fixture.sim.releaseNextRead(fixture.server) }
        // Client 2 was absent for six Volumes; from here the two alternate.
        for index in 0..<3 { _ = fixture.fetch(2, "back-\(index)") }
        let order = fixture.drain()
        XCTAssertEqual(order.filter { $0.hasPrefix("back") }.count, 3)
        XCTAssertEqual(Set(order.prefix(6).map { $0.prefix(4) }).count, 2)
        XCTAssertEqual(order.prefix(6).filter { $0.hasPrefix("back") }.count, 3, "\(order)")
        XCTAssertServingIdle(fixture.server)
    }

    // equal credit buys equal bytes, not equal numbers of Volumes
    func testWeightsShareBytesNotVolumes() {
        let fixture = ServingFixture(clients: 3, maxConcurrentContentRequests: 1)
        for client in [1, 2] { fixture.server.ledger.setServingPriority(gib, for: fixture.clients[client].peer) }
        _ = fixture.fetch(0, "holder")
        for index in 0..<4 {
            let root = "large-\(index)"
            fixture.server.volumes[root] = [ContentEntry(cid: root, data: Data(count: 4_000))]
            _ = fixture.sim.fetchVolume(root, from: fixture.server, on: fixture.clients[1])
        }
        fixture.sim.runHoldingReads(fixture.server)
        for index in 0..<20 { _ = fixture.fetch(2, "small-\(index)") }
        let order = fixture.drain()
        XCTAssertEqual(order.count, 24)
        // A large Volume is some forty small ones: after its first, the
        // other peer's twenty all go before its second.
        XCTAssertLessThanOrEqual(order.prefix(21).filter { $0.hasPrefix("large") }.count, 2, "\(order)")
        XCTAssertServingIdle(fixture.server)
    }

    // MARK: - Shares, the rest and the application's own turns

    // what is in no share (the node's chains, its operator's own files) goes before any share
    func testContentInNoShareGoesBeforeAnyShare() {
        let fixture = ServingFixture(clients: 3, maxConcurrentContentRequests: 1)
        let paid = (0..<8).map { "paid-\($0)" }
        fixture.share("app", weight: 1_000, paid)
        _ = fixture.fetch(0, "holder")
        // The app's files are asked for first, and by a peer with standing.
        fixture.server.ledger.setServingPriority(4 * gib, for: fixture.clients[1].peer)
        for root in paid { _ = fixture.fetch(1, root) }
        for index in 0..<4 { _ = fixture.fetch(2, "free-\(index)") }
        let order = fixture.drain()
        XCTAssertEqual(Array(order.prefix(4)), (0..<4).map { "free-\($0)" })
        XCTAssertEqual(Array(order.dropFirst(4)), paid)
        XCTAssertGreaterThan(fixture.server.core.servingShares["app"]?.servedBytes ?? 0, 0)
        XCTAssertServingIdle(fixture.server)
    }

    // shares divide what is left among themselves by weight, whoever asks
    func testSharesDivideWhatIsLeftByWeight() {
        let fixture = ServingFixture(clients: 3, maxConcurrentContentRequests: 1)
        let big = (0..<12).map { "big-\($0)" }
        let low = (0..<4).map { "low-\($0)" }
        fixture.share("big", weight: 0.003, big)
        fixture.share("low", weight: 0.001, low)
        _ = fixture.fetch(0, "holder")
        for root in big { _ = fixture.fetch(1, root) }
        for root in low { _ = fixture.fetch(2, root) }
        let order = fixture.drain()
        // Three of the one's Volumes to each of the other's, whatever unit
        // the weights are in.
        let lows = order.indices.filter { order[$0].hasPrefix("low") }
        XCTAssertEqual(lows.count, 4)
        for (earlier, later) in zip(lows, lows.dropFirst()) {
            XCTAssertTrue((2...4).contains(later - earlier - 1), "\(order)")
        }
        XCTAssertServingIdle(fixture.server)
    }

    // a file in two shares is served on whichever is behind when its turn comes
    func testAFileInTwoSharesDrawsOnBoth() {
        let fixture = ServingFixture(clients: 3, maxConcurrentContentRequests: 1)
        let both = (0..<12).map { "both-\($0)" }
        let only = (0..<12).map { "only-\($0)" }
        fixture.share("a", weight: 1, both)
        fixture.share("b", weight: 1, both + only)
        _ = fixture.fetch(0, "holder")
        for root in both { _ = fixture.fetch(1, root) }
        for root in only { _ = fixture.fetch(2, root) }
        let order = fixture.drain()
        // All of one share and half of the other: three in four.
        XCTAssertEqual(order.prefix(12).filter { $0.hasPrefix("both") }.count, 9, "\(order)")
        XCTAssertGreaterThan(fixture.server.core.servingShares["a"]?.servedBytes ?? 0, 0)
        XCTAssertGreaterThan(fixture.server.core.servingShares["b"]?.servedBytes ?? 0, 0)
        XCTAssertServingIdle(fixture.server)
    }

    // what a share served is not taken from the standing of the peer that asked
    func testAShareSparesTheAskingPeersStanding() {
        let fixture = ServingFixture(clients: 2, maxConcurrentContentRequests: 1)
        fixture.server.ledger.setStanding(1_000_000, for: fixture.clients[1].peer)
        fixture.share("app", weight: 1, ["paid"])
        _ = fixture.fetch(0, "holder")
        let paid = fixture.fetch(1, "paid")
        _ = fixture.drain()
        XCTAssertTrue(fixture.served(paid, 1, "paid"))
        XCTAssertEqual(fixture.server.ledger.standing(for: fixture.clients[1].peer), 1_000_000)
        let own = fixture.fetch(1, "own")
        fixture.open()
        XCTAssertTrue(fixture.served(own, 1, "own"))
        XCTAssertLessThan(fixture.server.ledger.standing(for: fixture.clients[1].peer), 1_000_000)
    }

    // however many peers without credit ask, together they weigh what one does
    func testManyNewIdentitiesWeighWhatOneDoes() {
        let fixture = ServingFixture(clients: 7, maxConcurrentContentRequests: 1)
        fixture.server.ledger.setServingPriority(gib, for: fixture.clients[1].peer)
        _ = fixture.fetch(0, "holder")
        for index in 0..<20 { _ = fixture.fetch(1, "s1-\(index)") }
        for stranger in 2..<7 {
            for index in 0..<8 { _ = fixture.fetch(stranger, "s\(stranger)-\(index)") }
        }
        let order = fixture.drain()
        // While the credited peer still waits, it has every other Volume
        // against five identities, and those five take turns.
        let contested = order.prefix(40)
        XCTAssertTrue((19...21).contains(contested.filter { $0.hasPrefix("s1-") }.count), "\(order)")
        for stranger in 2..<7 {
            XCTAssertTrue(
                (3...5).contains(contested.filter { $0.hasPrefix("s\(stranger)-") }.count), "\(order)")
        }
        XCTAssertServingIdle(fixture.server)
    }

    // standing that is too little to help does not rank a peer behind strangers
    func testLittleStandingIsNeverWorseThanNone() {
        let fixture = ServingFixture(clients: 3, maxConcurrentContentRequests: 1)
        fixture.server.ledger.setServingPriority(1_024, for: fixture.clients[1].peer)
        _ = fixture.fetch(0, "holder")
        for index in 0..<6 { _ = fixture.fetch(1, "little-\(index)") }
        for index in 0..<6 { _ = fixture.fetch(2, "none-\(index)") }
        let order = fixture.drain()
        XCTAssertGreaterThanOrEqual(order.prefix(6).filter { $0.hasPrefix("little") }.count, 3, "\(order)")
        XCTAssertServingIdle(fixture.server)
    }

    // a share taken away while requests wait leaves them served with the rest
    func testRemovedShareIsServedWithTheRest() {
        let fixture = ServingFixture(clients: 2, maxConcurrentContentRequests: 1)
        fixture.share("app", weight: 5, ["paid-0", "paid-1"])
        _ = fixture.fetch(0, "holder")
        let fetches = (0..<2).map { fixture.fetch(1, "paid-\($0)") }
        fixture.share("app", weight: 0, [])
        XCTAssertNil(fixture.server.core.servingShares["app"])
        _ = fixture.drain()
        for (index, fetch) in fetches.enumerated() { XCTAssertTrue(fixture.served(fetch, 1, "paid-\(index)")) }
        XCTAssertServingIdle(fixture.server)
    }

    // a file dropped from a share while requests for it wait is the node's own again
    func testAFileDroppedFromAShareGoesAhead() {
        let fixture = ServingFixture(clients: 3, maxConcurrentContentRequests: 1)
        fixture.share("app", weight: 1, ["kept", "dropped"])
        fixture.share("other", weight: 1_000, (0..<4).map { "other-\($0)" })
        _ = fixture.fetch(0, "holder")
        for index in 0..<4 { _ = fixture.fetch(1, "other-\(index)") }
        _ = fixture.fetch(2, "dropped")
        fixture.share("app", weight: 1, ["kept"])
        let order = fixture.drain()
        XCTAssertEqual(order.first, "dropped", "\(order)")
        XCTAssertServingIdle(fixture.server)
    }

    // the application's own serving waits in the same queue, by the same weights
    func testApplicationTurnsShareTheQueue() {
        let fixture = ServingFixture(clients: 2, maxConcurrentContentRequests: 1)
        fixture.share("app", weight: 3, ["page"])
        fixture.share("other", weight: 1, (0..<4).map { "peer-\($0)" })
        _ = fixture.fetch(0, "holder")
        for index in 0..<4 { _ = fixture.fetch(1, "peer-\(index)") }
        let turns = (0..<6).map { _ in fixture.turn("page") }
        XCTAssertEqual(fixture.waiting, 10)
        XCTAssertTrue(turns.allSatisfy { fixture.sim.result(of: $0, on: fixture.server) == nil })

        // Free the slot one Volume at a time; a turn is given back with its bytes.
        var order: [String] = []
        fixture.sim.releaseNextRead(fixture.server)
        while order.count < 10 {
            if let turn = turns.first(where: {
                fixture.sim.result(of: $0, on: fixture.server) == .flag(true)
                    && fixture.server.core.servingTurns.contains($0)
            }) {
                order.append("page")
                fixture.finish(turn, bytes: 25)
            } else {
                order.append("peer")
                fixture.sim.releaseNextRead(fixture.server)
            }
        }
        // Three pages to each peer Volume while both wait.
        XCTAssertEqual(order.prefix(8).filter { $0 == "page" }.count, 6, "\(order)")
        XCTAssertEqual(fixture.server.core.servingShares["app"]?.servedBytes, 150)
        fixture.open()
        XCTAssertServingIdle(fixture.server)
    }

    // a turn nobody waits for any more leaves the queue; a stopped node answers no
    func testCancelledAndStoppedTurns() {
        let fixture = ServingFixture(clients: 1, maxConcurrentContentRequests: 1)
        _ = fixture.fetch(0, "holder")
        let gone = fixture.turn("page")
        let kept = fixture.turn("page")
        XCTAssertEqual(fixture.waiting, 2)
        fixture.sim.cancel(gone, on: fixture.server)
        XCTAssertEqual(fixture.waiting, 1)
        XCTAssertEqual(fixture.sim.result(of: gone, on: fixture.server), .flag(false))
        fixture.sim.stop(fixture.server)
        XCTAssertEqual(fixture.sim.result(of: kept, on: fixture.server), .flag(false))
        XCTAssertEqual(fixture.waiting, 0)
        fixture.open()
        XCTAssertServingIdle(fixture.server)
    }

    // a turn that is never given back holds its slot only as long as a request may take
    func testATurnNotGivenBackLapses() {
        let sim = Simulation()
        let server = sim.node(requestTimeout: .seconds(15), maxConcurrentContentRequests: 1)
        sim.send(.command(.setServingShare(name: "app", weight: 1, roots: ["page"])), to: server)
        let first = sim.request(.takeServingTurn(rootCID: "page", requester: "first"), on: server)
        sim.send(.command(.finishServingTurn(first, bytes: 100)), to: server)
        let slow = sim.request(.takeServingTurn(rootCID: "page", requester: "slow"), on: server)
        XCTAssertEqual(sim.result(of: slow, on: server), .flag(true))
        let next = sim.request(.takeServingTurn(rootCID: "page", requester: "next"), on: server)
        sim.run(for: .seconds(14))
        XCTAssertNil(sim.result(of: next, on: server))
        sim.run(for: .seconds(2))
        XCTAssertEqual(sim.result(of: next, on: server), .flag(true))
        // It is counted as a Volume of the usual size, not as nothing.
        XCTAssertEqual(server.core.servingShares["app"]?.servedBytes, 200)
        // Given back late, it changes nothing.
        sim.send(.command(.finishServingTurn(slow, bytes: 10)), to: server)
        XCTAssertEqual(server.core.diagnostics.servingSlotsHeld, 1)
        sim.send(.command(.finishServingTurn(next, bytes: 10)), to: server)
        XCTAssertServingIdle(server)
    }

    // with slots to spare, a rate alone makes weights count: slots are
    // granted one Volume's time apart, heaviest account first
    func testARateSharesByWeightWithSlotsToSpare() {
        let fixture = ServingFixture(clients: 1, servingBytesPerSecond: 1_000)
        fixture.server.stallsStorage = false
        fixture.share("app", weight: 3, ["paid"])
        fixture.share("other", weight: 1, ["free"])
        let first = fixture.sim.request(.takeServingTurn(rootCID: "paid", requester: "v"), on: fixture.server)
        fixture.sim.send(.command(.finishServingTurn(first, bytes: 100)), to: fixture.server)
        var waiting: [RequestID: String] = [:]
        for index in 0..<24 {
            let root = index % 2 == 0 ? "free" : "paid"
            waiting[fixture.sim.request(
                .takeServingTurn(rootCID: root, requester: "v\(index)"), on: fixture.server)] = root
        }
        XCTAssertEqual(fixture.waiting, 24)
        var order: [String] = []
        while !waiting.isEmpty {
            XCTAssertTrue(fixture.sim.run(
                until: { waiting.keys.contains { fixture.sim.result(of: $0, on: fixture.server) != nil } },
                timeout: .seconds(5)))
            for turn in waiting.keys.sorted(by: { $0.rawValue < $1.rawValue })
            where fixture.sim.result(of: turn, on: fixture.server) != nil {
                order.append(waiting.removeValue(forKey: turn) ?? "")
                fixture.sim.send(.command(.finishServingTurn(turn, bytes: 100)), to: fixture.server)
            }
        }
        XCTAssertEqual(order.prefix(16).filter { $0 == "paid" }.count, 12, "\(order)")
        XCTAssertServingIdle(fixture.server)
    }

    // with a rate set, serving takes at least as long as the bytes need
    func testServingKeepsToItsRate() {
        let fixture = ServingFixture(clients: 1, servingBytesPerSecond: 100)
        fixture.server.stallsStorage = false
        let start = fixture.sim.now
        var turns = 0
        // Ten turns of 100 bytes at 100 bytes a second.
        for _ in 0..<10 {
            let turn = fixture.sim.request(
                .takeServingTurn(rootCID: "page", requester: "visitor"), on: fixture.server)
            XCTAssertTrue(fixture.sim.run(
                until: { fixture.sim.result(of: turn, on: fixture.server) != nil }, timeout: .seconds(30)))
            XCTAssertEqual(fixture.sim.result(of: turn, on: fixture.server), .flag(true))
            fixture.sim.send(.command(.finishServingTurn(turn, bytes: 100)), to: fixture.server)
            turns += 1
        }
        // The tenth turn starts once the first nine are paid for.
        let elapsed = fixture.sim.now - start
        XCTAssertGreaterThanOrEqual(elapsed, .seconds(9))
        XCTAssertLessThan(elapsed, .seconds(10))
        XCTAssertEqual(turns, 10)
        fixture.sim.run(for: .seconds(2))
        XCTAssertServingIdle(fixture.server)
    }

    // the serving slot total must be positive
    func testConfigurationValidation() throws {
        let key = Simulation().signingKey(index: 0)
        func config(
            concurrent: Int = 1, rate: Double = 0, perGiB: Double = 1, rest: Double = 1
        ) -> IvyConfig {
            IvyConfig(
                signingKey: key, listenPort: 0, maxConcurrentContentRequests: concurrent,
                servingBytesPerSecond: rate, servingWeightPerGiB: perGiB, servingRestWeight: rest)
        }
        XCTAssertThrowsError(try config(concurrent: 0).validate())
        XCTAssertNoThrow(try config(concurrent: 1).validate())
        XCTAssertThrowsError(try config(rate: -1).validate())
        XCTAssertThrowsError(try config(perGiB: -1).validate())
        XCTAssertThrowsError(try config(perGiB: .infinity).validate())
        XCTAssertThrowsError(try config(rest: 0).validate())
        XCTAssertNoThrow(try config(rate: 1_000_000, perGiB: 0, rest: 0.5).validate())
    }

    // a deep queue from one peer is admitted and served in arrival order
    func testDeepQueueIsServedInOrder() {
        let sim = Simulation()
        let server = sim.node(requestTimeout: .seconds(3_600), maxConcurrentContentRequests: 1)
        server.volumes["root"] = [ContentEntry(cid: "root", data: Data("bytes".utf8))]
        let peer = ServingRawPeer(sim, to: server, index: 1)
        server.stallsStorage = true
        // Request 1 takes the only slot and 5,000 more wait behind it.
        for id in 1...5_001 { peer.send(.volumeRequest(requestID: UInt64(id), rootCID: "root")) }
        sim.runHoldingReads(server)
        XCTAssertEqual(server.core.diagnostics.servingRequestsWaiting, 5_000)
        XCTAssertEqual(server.core.diagnostics.servingSlotsHeld, 1)
        XCTAssertEqual(server.core.waitingServingAccounts.count, 1)

        sim.releaseStorage(server)
        sim.run(until: { server.core.serving.isEmpty }, timeout: .seconds(600))
        sim.run(for: .seconds(1))
        peer.read()
        XCTAssertEqual(peer.unavailable, [])
        XCTAssertEqual(peer.chunks.map(\.requestID), (1...5_001).map(UInt64.init))
        XCTAssertServingIdle(server)
        XCTAssertTrue(server.core.servingTickets.isEmpty)
    }

    // MARK: - Beyond the reference suite

    // A duplicate (same peer, session, request ID) is refused while the
    // first is waiting, while it is being served, and not afterwards.
    func testDuplicateRequestIsRefusedWithContentUnavailable() {
        let sim = Simulation()
        let server = sim.node(requestTimeout: .seconds(3_600), maxConcurrentContentRequests: 1)
        server.volumes["root"] = servingSmallVolume("root")
        server.bundles["root"] = ["root"]
        let peer = ServingRawPeer(sim, to: server, index: 1)
        let other = ServingRawPeer(sim, to: server, index: 2)
        server.stallsStorage = true

        peer.send(.volumeRequest(requestID: 1, rootCID: "root"))
        peer.send(.volumeRequest(requestID: 2, rootCID: "root"))
        sim.runHoldingReads(server)
        XCTAssertEqual(server.core.diagnostics.servingSlotsHeld, 1)
        XCTAssertEqual(server.core.diagnostics.servingRequestsWaiting, 1)

        // The same ID again, whatever kind of request reuses it.
        peer.send(.volumeRequest(requestID: 1, rootCID: "root"))
        peer.send(.volumeBundleRequest(requestID: 1, rootCID: "root"))
        peer.send(.volumeRequest(requestID: 2, rootCID: "root"))
        peer.send(.volumeBundleRequest(requestID: 2, rootCID: "root"))
        // Another peer's request with the same ID is its own request.
        other.send(.volumeRequest(requestID: 1, rootCID: "root"))
        sim.runHoldingReads(server)
        peer.read()
        other.read()
        XCTAssertEqual(peer.unavailable, [1, 1, 2, 2])
        XCTAssertEqual(other.unavailable, [])
        XCTAssertEqual(server.core.diagnostics.servingSlotsHeld, 1)
        XCTAssertEqual(server.core.diagnostics.servingRequestsWaiting, 2)

        sim.releaseStorage(server)
        sim.run(for: .seconds(1))
        peer.read()
        other.read()
        // The refusals did not disturb the requests they duplicated.
        XCTAssertEqual(peer.unavailable, [1, 1, 2, 2])
        XCTAssertNotNil(peer.archive(requestID: 1, rootCID: "root"))
        XCTAssertNotNil(peer.archive(requestID: 2, rootCID: "root"))
        XCTAssertNotNil(other.archive(requestID: 1, rootCID: "root"))
        XCTAssertServingIdle(server)

        // Once answered, the ID is free again.
        XCTAssertEqual(peer.chunks.map(\.requestID), [1, 2])
        peer.send(.volumeRequest(requestID: 1, rootCID: "root"))
        sim.run(for: .seconds(1))
        peer.read()
        XCTAssertEqual(peer.chunks.map(\.requestID), [1, 2, 1])
        XCTAssertEqual(peer.unavailable, [1, 1, 2, 2])
        XCTAssertServingIdle(server)
    }

    // A peer that keeps waiting keeps its place: asking again while it waits
    // does not move it ahead of a peer already waiting.
    func testWaitingPeerKeepsItsPlaceWhenItAsksAgain() {
        let fixture = ServingFixture(clients: 3, maxConcurrentContentRequests: 1)
        _ = fixture.fetch(0, "holder")
        _ = fixture.fetch(1, "a-0")
        _ = fixture.fetch(2, "b-0")
        for index in 1..<5 { _ = fixture.fetch(1, "a-\(index)") }
        fixture.open()
        // Neither has credit: the two take turns while both wait.
        XCTAssertEqual(
            fixture.server.volumeReads,
            ["holder", "a-0", "b-0", "a-1", "a-2", "a-3", "a-4"])
        XCTAssertServingIdle(fixture.server)
    }

    // A peer that joins the queue late takes turns from there on: it cannot
    // claim the slots it did not wait for.
    func testLateJoinerStartsWhereTheQueueIs() {
        let fixture = ServingFixture(clients: 3, maxConcurrentContentRequests: 1)
        _ = fixture.fetch(0, "holder")
        for index in 0..<10 { _ = fixture.fetch(1, "early-\(index)") }
        for _ in 0..<6 { fixture.sim.releaseNextRead(fixture.server) }
        _ = fixture.fetch(2, "late-0")
        _ = fixture.fetch(2, "late-1")
        fixture.open()
        XCTAssertEqual(
            Array(fixture.server.volumeReads.dropFirst(7)),
            ["early-6", "late-0", "early-7", "late-1", "early-8", "early-9"])
        XCTAssertServingIdle(fixture.server)
    }

    // The node's own reads take a free slot without queueing, and count
    // against the slots remote requests wait for.
    func testLocalReadTakesAFreeSlotWithoutQueueing() {
        let fixture = ServingFixture(clients: 1, maxConcurrentContentRequests: 1)
        let server = fixture.server
        server.volumes["mine"] = servingSmallVolume("mine")

        let local = fixture.sim.request(
            .fetchVolume(rootCID: "mine", maximumArchiveBytes: .max, maximumEntries: .max), on: server)
        fixture.sim.runHoldingReads(server)
        XCTAssertEqual(server.volumeReads, ["mine"])
        XCTAssertEqual(server.core.diagnostics.servingSlotsHeld, 1)
        XCTAssertEqual(fixture.waiting, 0)

        // A remote request waits for the slot the local read holds.
        let remote = fixture.fetch(0, "remote")
        XCTAssertEqual(fixture.waiting, 1)
        XCTAssertEqual(server.volumeAuthorizations, [])

        // With no slot free, a second local read does not queue for one:
        // it never reaches storage.
        let second = fixture.sim.request(
            .fetchVolume(rootCID: "mine", maximumArchiveBytes: .max, maximumEntries: .max), on: server)
        fixture.sim.runHoldingReads(server)
        XCTAssertEqual(server.volumeReads, ["mine"])
        XCTAssertEqual(fixture.waiting, 1)

        fixture.sim.releaseNextRead(server)
        XCTAssertEqual(
            fixture.sim.volume(local, on: server)?.entries,
            Dictionary(uniqueKeysWithValues: servingSmallVolume("mine").map { ($0.cid, $0.data) }))
        // The freed slot went to the waiting remote request.
        XCTAssertEqual(server.volumeAuthorizations, ["remote"])
        XCTAssertEqual(fixture.waiting, 0)
        fixture.open()
        XCTAssertTrue(fixture.served(remote, 0, "remote"))
        fixture.sim.cancel(second, on: server)
        fixture.sim.run(for: .seconds(1))
        XCTAssertServingIdle(server)
    }

    // A local read takes a free slot even while that slot's would-be waiters
    // do not exist yet: with a slot free it never waits behind anyone.
    func testLocalReadHoldsASlotRemoteRequestsWaitFor() {
        let fixture = ServingFixture(clients: 1, maxConcurrentContentRequests: 2)
        let server = fixture.server
        server.volumes["mine"] = servingSmallVolume("mine")
        _ = fixture.fetch(0, "holder")
        let local = fixture.sim.request(
            .fetchVolume(rootCID: "mine", maximumArchiveBytes: .max, maximumEntries: .max), on: server)
        fixture.sim.runHoldingReads(server)
        XCTAssertEqual(server.volumeReads, ["holder", "mine"])
        XCTAssertEqual(server.core.diagnostics.servingSlotsHeld, 2)
        let waiter = fixture.fetch(0, "waiter")
        XCTAssertEqual(fixture.waiting, 1)
        fixture.open()
        XCTAssertEqual(
            fixture.sim.volume(local, on: server)?.entries,
            Dictionary(uniqueKeysWithValues: servingSmallVolume("mine").map { ($0.cid, $0.data) }))
        XCTAssertTrue(fixture.served(waiter, 0, "waiter"))
        XCTAssertServingIdle(server)
    }

    // MARK: - Property: shares follow weights, and everyone is served

    /// Many peers with random credit and random backlogs of equal Volumes
    /// contend for a few slots. While every peer still has requests waiting,
    /// each peer's share of the grants tracks its credit, in direct
    /// proportion, to within one Volume;
    /// each peer's own requests are granted in arrival order; the virtual
    /// time never moves backwards; and every request is served in the end.
    func testWeightedSharesConvergeAndEveryRequestIsServed() {
        for seed in UInt64(1)...6 {
            var random = CoreRandom.seeded(seed &* 0x5DEECE66D)
            let sim = Simulation(seed: seed)
            let slots = Int.random(in: 1...3, using: &random)
            let server = sim.node(requestTimeout: .seconds(3_600), maxConcurrentContentRequests: slots)
            server.volumes["root"] = [ContentEntry(cid: "root", data: Data("bytes".utf8))]
            let holder = ServingRawPeer(sim, to: server, index: 0)
            let peerCount = Int.random(in: 3...9, using: &random)
            let peers = (1...peerCount).map { ServingRawPeer(sim, to: server, index: $0) }
            var counts: [Int] = []
            var weights: [Double] = []
            for peer in peers {
                // Between 1 GiB and 16 GiB of credit.
                let credit = pow(2, Double.random(in: 30...34, using: &random))
                weights.append(credit)
                server.ledger.setServingPriority(credit, for: peer.peer)
                counts.append(Int.random(in: 20...120, using: &random))
            }
            let totalWeight = weights.reduce(0, +)

            // Every slot is busy, then every peer queues its backlog, interleaved.
            server.stallsStorage = true
            for id in 1...slots { holder.send(.volumeRequest(requestID: UInt64(id), rootCID: "root")) }
            sim.runHoldingReads(server)
            XCTAssertEqual(server.core.diagnostics.servingSlotsHeld, slots, "seed \(seed)")
            var sent = [Int](repeating: 0, count: peerCount)
            var unsent = peers.indices.filter { counts[$0] > 0 }
            while !unsent.isEmpty {
                let pick = Int.random(in: 0..<unsent.count, using: &random)
                let index = unsent[pick]
                sent[index] += 1
                peers[index].send(.volumeRequest(requestID: UInt64(sent[index]), rootCID: "root"))
                if sent[index] == counts[index] { unsent.remove(at: pick) }
            }
            let total = counts.reduce(0, +)
            XCTAssertEqual(server.core.diagnostics.servingRequestsWaiting, total, "seed \(seed)")

            // Drain, watching the virtual time.
            sim.releaseStorage(server)
            var lastVirtualTime = server.core.servingVirtualTime
            var steps = 0
            while !server.core.serving.isEmpty, steps < 100_000 {
                sim.run(for: .milliseconds(1))
                XCTAssertGreaterThanOrEqual(server.core.servingVirtualTime, lastVirtualTime, "seed \(seed)")
                lastVirtualTime = server.core.servingVirtualTime
                steps += 1
            }
            sim.run(for: .seconds(1))

            // Grants, in order, by peer.
            let indexOf = Dictionary(uniqueKeysWithValues: peers.enumerated().map { ($1.peer, $0) })
            let grants = server.volumeAuthorizationPeers.compactMap { indexOf[$0] }
            XCTAssertEqual(grants.count, total, "seed \(seed)")

            // While all peers wait, peer i has had t * w_i grants, give or
            // take one, when the queue stands at t; so after N grants its
            // count is within (-n * w_i / W, 1) of its share N * w_i / W.
            var granted = [Int](repeating: 0, count: peerCount)
            for (position, index) in grants.enumerated() {
                granted[index] += 1
                let n = Double(position + 1)
                for other in peers.indices {
                    let share = n * weights[other] / totalWeight
                    let error = Double(granted[other]) - share
                    XCTAssertGreaterThan(
                        error, -Double(peerCount) * weights[other] / totalWeight - 1e-6,
                        "seed \(seed) grant \(position) peer \(other)")
                    XCTAssertLessThan(error, 1 + 1e-6, "seed \(seed) grant \(position) peer \(other)")
                }
                // Past the first exhausted backlog the remaining peers split its share.
                if granted[index] == counts[index] { break }
            }

            // Every request of every peer was served, each peer's in arrival order.
            holder.read()
            XCTAssertEqual(holder.chunks.count, slots, "seed \(seed)")
            for (index, peer) in peers.enumerated() {
                peer.read()
                XCTAssertEqual(peer.unavailable, [], "seed \(seed) peer \(index)")
                XCTAssertEqual(
                    peer.chunks.map(\.requestID), (1...counts[index]).map(UInt64.init),
                    "seed \(seed) peer \(index)")
            }
            XCTAssertServingIdle(server)
        }
    }
}
