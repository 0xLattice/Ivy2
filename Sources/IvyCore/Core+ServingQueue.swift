#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Tally

/// What holds or waits for a serving slot: a peer's request on a session, or
/// a turn the application took to serve a Volume itself (over HTTP, say).
enum ServingClaim: Hashable, Sendable {
    case session(InboundContentRequest)
    case turn(RequestID)
}

/// Whom a served Volume is charged to.
enum ServingAccount: Hashable, Sendable {
    /// Content the application put in a share, whoever asks for it.
    case share(String)
    /// A peer with standing, weighted in proportion to it.
    case peer(PeerID)
    /// Everything else, as one account however many ask.
    case rest

    /// Shares are served from what the node's own content leaves.
    var isShare: Bool {
        if case .share = self { return true }
        return false
    }
}

/// Content the application serves for someone else, weighted as one account:
/// a publisher's files, an application's release. Requests for its roots are
/// charged to it, and wait behind requests for content in no share: what a
/// node holds for itself (its chains, its operator's own files) comes first,
/// and shares divide what that leaves, among themselves by weight.
public struct ServingShare: Sendable, Equatable {
    public var weight: Double
    public var roots: Set<String>
    /// Volume bytes served on this share's account since it was first set.
    public var servedBytes: UInt64

    public init(weight: Double, roots: Set<String>, servedBytes: UInt64 = 0) {
        self.weight = weight
        self.roots = roots
        self.servedBytes = servedBytes
    }
}

struct ServingTicket: Sendable {
    /// Every account the claim may be charged to; it waits in each, and is
    /// charged to the one that is served first.
    let accounts: [ServingAccount]
    let root: String
    let peer: PeerID?
    let requester: String
    let arrival: UInt64
}

/// What a claim holding a slot was charged, settled when it lets go.
struct ServingCharge: Sendable {
    let account: ServingAccount
    /// The account's weight when the slot was granted; 0 when the slot was
    /// free and nothing was charged.
    let weight: Double
    /// The bytes it was charged ahead, against the account and against the
    /// rate, before the Volume's size was known.
    let ahead: Double
    var bytes = 0
}

/// One requester's waiting claims on an account.
struct WaitingRequester: Sendable {
    var pass: Double
    /// Waiting claims in arrival order, from `head`; granted ones before it
    /// are dropped in batches so a deep queue is not shifted on every grant.
    private var claims: [(claim: ServingClaim, arrival: UInt64)] = []
    private var head = 0

    init(pass: Double) {
        self.pass = pass
    }

    var first: (claim: ServingClaim, arrival: UInt64)? {
        head < claims.count ? claims[head] : nil
    }

    var isEmpty: Bool { head == claims.count }
    var count: Int { claims.count - head }
    var waiting: ArraySlice<(claim: ServingClaim, arrival: UInt64)> { claims[head...] }

    mutating func append(_ claim: ServingClaim, arrival: UInt64) {
        claims.append((claim, arrival))
    }

    mutating func remove(_ claim: ServingClaim) {
        if first?.claim == claim {
            head += 1
            if head >= 64, head * 2 >= claims.count {
                claims.removeFirst(head)
                head = 0
            }
        } else {
            claims.removeFirst(head)
            head = 0
            claims.removeAll { $0.claim == claim }
        }
    }
}

/// An account with claims waiting. Inside it requesters take turns: the one
/// granted least often while waiting goes next, the older claim among equals.
struct WaitingServingAccount: Sendable {
    private(set) var requesters: [String: WaitingRequester] = [:]
    private var turn = 0.0

    var isEmpty: Bool { requesters.isEmpty }

    var first: (claim: ServingClaim, arrival: UInt64, requester: String)? {
        var chosen: (claim: ServingClaim, arrival: UInt64, requester: String, pass: Double)?
        for (name, requester) in requesters {
            guard let claim = requester.first else { continue }
            if let current = chosen,
               requester.pass > current.pass
                || (requester.pass == current.pass && claim.arrival > current.arrival) {
                continue
            }
            chosen = (claim.claim, claim.arrival, name, requester.pass)
        }
        return chosen.map { ($0.claim, $0.arrival, $0.requester) }
    }

    /// A requester that starts waiting begins one turn behind those waiting
    /// and keeps its place while it waits, so asking again cannot jump them.
    mutating func append(_ claim: ServingClaim, requester name: String, arrival: UInt64) {
        var requester = requesters[name] ?? WaitingRequester(pass: turn + 1)
        requester.append(claim, arrival: arrival)
        requesters[name] = requester
    }

    mutating func remove(_ claim: ServingClaim, requester name: String) {
        guard var requester = requesters[name] else { return }
        requester.remove(claim)
        requesters[name] = requester.isEmpty ? nil : requester
    }

    /// Removes a granted claim and moves its requester to the back.
    mutating func grant(_ claim: ServingClaim, requester name: String) {
        if let pass = requesters[name]?.pass {
            turn = max(turn, pass)
            requesters[name]?.pass = pass + 1
        }
        remove(claim, requester: name)
    }
}

extension IvyCore {
    // MARK: - Accounts

    /// An account's weight in contended serving. A share weighs what the
    /// application set, against the other shares. A peer weighs
    /// `servingWeightPerGiB` for each GiB of standing (the bytes it paid for
    /// or served this node verified, less the Volume bytes this node served
    /// it), in direct proportion, so splitting standing over several
    /// identities gains nothing; everything else weighs `servingRestWeight`
    /// together, so a thousand new identities weigh what one does. Standing
    /// that weighs less than the rest is no account of its own (0): that
    /// peer is served with the rest, never behind it. Peers with an account
    /// of their own keep out of the rest, so those without standing have the
    /// whole of it.
    func servingWeight(of account: ServingAccount) -> Double {
        switch account {
        case .share(let name):
            return servingShares[name]?.weight ?? 0
        case .peer(let peer):
            let weight = max(0, ledger.servingPriority(for: peer)) / 1_073_741_824
                * config.servingWeightPerGiB
            return weight >= config.servingRestWeight ? weight : 0
        case .rest:
            return config.servingRestWeight
        }
    }

    /// Shares and the node's own content each keep a virtual time: their
    /// weights are not in one unit.
    private func servingVirtualTime(for account: ServingAccount) -> Double {
        account.isShare ? servingShareVirtualTime : servingVirtualTime
    }

    /// Where an account stands: what it has had for its weight, never behind
    /// the virtual time, so an account that stayed away gains no backlog.
    private func servingPass(of account: ServingAccount) -> Double {
        let time = servingVirtualTime(for: account)
        return max(servingPasses[account] ?? time, time)
    }

    /// The accounts a request may be charged to: every share covering its
    /// root, in each of which it waits, to be charged to whichever is served
    /// first; or, for content in no share, the peer's own account if it has
    /// one, else the rest.
    private func servingAccounts(root: String, peer: PeerID?) -> [ServingAccount] {
        if let names = servingShareNames[root], !names.isEmpty {
            return names.sorted().map { .share($0) }
        }
        if let peer, servingWeight(of: .peer(peer)) > 0 { return [.peer(peer)] }
        return [.rest]
    }

    mutating func setServingShare(name: String, weight: Double, roots: [String]) {
        if let old = servingShares[name] {
            for root in old.roots {
                servingShareNames[root]?.remove(name)
                if servingShareNames[root]?.isEmpty == true { servingShareNames[root] = nil }
            }
        }
        if weight.isFinite, weight > 0 {
            let roots = Set(roots)
            servingShares[name] = ServingShare(
                weight: weight, roots: roots, servedBytes: servingShares[name]?.servedBytes ?? 0)
            for root in roots { servingShareNames[root, default: []].insert(name) }
        } else {
            servingShares[name] = nil
        }
        refileServingTickets(waitingOn: .share(name))
        dispatchServingSlots()
    }

    // MARK: - Slots

    var servingSlotsHeld: Int {
        servingContentRequests.count + servingTurns.count + activeLocalContentRequestCount
    }

    var hasFreeServingSlot: Bool { servingSlotsHeld < config.maxConcurrentContentRequests }

    /// Serving has sent more than `servingBytesPerSecond` allows so far.
    private var servingPaused: Bool {
        config.servingBytesPerSecond > 0 && now.uptime < servingPausedUntil
    }

    /// The size a Volume is taken to have until it is read: that of those
    /// served so far.
    private var usualVolumeBytes: Double {
        servedVolumes > 0 ? servedVolumeBytes / servedVolumes : 0
    }

    /// Counts bytes against `servingBytesPerSecond`, or gives back bytes
    /// counted ahead that were not sent.
    private mutating func countAgainstRate(_ bytes: Double) {
        guard config.servingBytesPerSecond > 0 else { return }
        let time = Duration.seconds(abs(bytes) / config.servingBytesPerSecond)
        if bytes >= 0 {
            servingPausedUntil = max(servingPausedUntil, now.uptime) + time
        } else {
            servingPausedUntil -= time
        }
    }

    /// Holds a slot for the claim and counts a Volume of the usual size
    /// against the rate, so slots are granted no faster than the rate sends.
    private mutating func holdServingSlot(
        _ claim: ServingClaim, account: ServingAccount, weight: Double
    ) {
        switch claim {
        case .session(let request): servingContentRequests.insert(request)
        case .turn(let id):
            servingTurns.insert(id)
            // As a peer's request does, a turn loses its slot once
            // `requestTimeout` has passed: a slow reader holds up no other.
            timers.set(.servingTurn(id), at: now.uptime + config.requestTimeout)
        }
        let ahead = usualVolumeBytes
        countAgainstRate(ahead)
        servingCharges[claim] = ServingCharge(account: account, weight: weight, ahead: ahead)
    }

    /// Admits a claim to be served, now or once a slot frees. True when it
    /// holds a slot already.
    ///
    /// With a free slot and nobody waiting, the claim is served at once and
    /// charged nothing, whoever asks: one requester alone may hold every
    /// slot. Under pressure it waits, and freed slots are shared among the
    /// waiting accounts in proportion to their weight (see `servingWeight`).
    /// A claim is never refused for load, and `requestTimeout` does not run
    /// while it waits. Local reads take any free slot without queueing: the
    /// node's own needs come first.
    mutating func takeServingSlotOrWait(
        _ claim: ServingClaim, root: String, peer: PeerID?, requester: String
    ) -> Bool {
        if servingTickets.isEmpty, hasFreeServingSlot, !servingPaused {
            let accounts = servingAccounts(root: root, peer: peer)
            holdServingSlot(claim, account: accounts[0], weight: 0)
            return true
        }
        nextServingTicketArrival &+= 1
        fileServingTicket(
            claim, root: root, peer: peer, requester: requester, arrival: nextServingTicketArrival)
        if servingPaused { timers.set(.servingRate, at: servingPausedUntil) }
        return false
    }

    private mutating func fileServingTicket(
        _ claim: ServingClaim, root: String, peer: PeerID?, requester: String, arrival: UInt64
    ) {
        let accounts = servingAccounts(root: root, peer: peer)
        servingTickets[claim] = ServingTicket(
            accounts: accounts, root: root, peer: peer, requester: requester, arrival: arrival)
        for account in accounts {
            waitingServingAccounts[account, default: WaitingServingAccount()]
                .append(claim, requester: requester, arrival: arrival)
        }
    }

    mutating func removeServingTicket(_ claim: ServingClaim) {
        guard let ticket = servingTickets.removeValue(forKey: claim) else { return }
        for account in ticket.accounts {
            waitingServingAccounts[account]?.remove(claim, requester: ticket.requester)
            if waitingServingAccounts[account]?.isEmpty == true {
                waitingServingAccounts[account] = nil
            }
        }
    }

    /// Claims waiting on an account that changed (a share set or removed, a
    /// peer's standing spent) are filed again under the accounts that apply
    /// now, keeping their place by arrival.
    private mutating func refileServingTickets(waitingOn account: ServingAccount) {
        guard let waiting = waitingServingAccounts[account] else { return }
        var claims: [ServingClaim] = []
        for requester in waiting.requesters.values { claims += requester.waiting.map(\.claim) }
        for claim in claims {
            guard let ticket = servingTickets[claim] else { continue }
            removeServingTicket(claim)
            fileServingTicket(
                claim, root: ticket.root, peer: ticket.peer, requester: ticket.requester,
                arrival: ticket.arrival)
        }
    }

    /// Hands freed slots to waiting claims. Content in no share goes before
    /// any share. Within each, the waiting account that has had least for
    /// its weight goes next (the heavier among equals, then the older
    /// claim). It is charged a Volume of the usual size when the slot
    /// is granted and the difference is settled when the Volume's size is
    /// known, so each waiting account's share of the bytes is in proportion
    /// to its weight, and so is its share of the slots meanwhile.
    mutating func dispatchServingSlots() {
        var granted: [ServingClaim] = []
        while hasFreeServingSlot, !servingTickets.isEmpty {
            if servingPaused {
                timers.set(.servingRate, at: servingPausedUntil)
                break
            }
            var chosen: (
                account: ServingAccount, claim: ServingClaim, arrival: UInt64,
                requester: String, pass: Double, weight: Double)?
            var spent: ServingAccount?
            for (account, waiting) in waitingServingAccounts {
                guard let claim = waiting.first else { continue }
                let pass = servingPass(of: account)
                let weight = servingWeight(of: account)
                guard weight > 0 else {
                    spent = account
                    break
                }
                if let current = chosen,
                   (account.isShare ? 1 : 0, pass, -weight, claim.arrival)
                    > (current.account.isShare ? 1 : 0, current.pass, -current.weight, current.arrival) {
                    continue
                }
                chosen = (account, claim.claim, claim.arrival, claim.requester, pass, weight)
            }
            if let spent {
                refileServingTickets(waitingOn: spent)
                continue
            }
            guard let next = chosen else { break }
            let weight = next.weight
            // Virtual time never moves backwards, or accounts joining after
            // it would start below those already waiting.
            if next.account.isShare {
                servingShareVirtualTime = max(servingShareVirtualTime, next.pass)
            } else {
                servingVirtualTime = max(servingVirtualTime, next.pass)
            }
            servingPasses[next.account] = next.pass + usualVolumeBytes / weight
            waitingServingAccounts[next.account]?.grant(next.claim, requester: next.requester)
            removeServingTicket(next.claim)
            holdServingSlot(next.claim, account: next.account, weight: weight)
            granted.append(next.claim)
        }
        if servingPasses.count > 2 * waitingServingAccounts.count + 64 {
            servingPasses = servingPasses.filter {
                $0.value > servingVirtualTime(for: $0.key) || waitingServingAccounts[$0.key] != nil
            }
        }
        for claim in granted {
            switch claim {
            case .session(let request): servingSlotGranted(request)
            case .turn(let id): complete(id, .flag(true))
            }
        }
    }

    /// Volume bytes left for a claim holding a slot. They count against the
    /// requesting peer's standing unless a share paid.
    mutating func recordServed(_ claim: ServingClaim, bytes: Int) {
        guard bytes > 0 else { return }
        servingCharges[claim]?.bytes += bytes
        if case .share(let name) = servingCharges[claim]?.account {
            servingShares[name]?.servedBytes += UInt64(bytes)
        } else if case .session(let request) = claim {
            ledger.recordServed(peer: request.peer, bytes: bytes)
        }
    }

    /// Gives back a claim's slot and what it was charged beyond the bytes
    /// it was served. False when it held none.
    @discardableResult
    mutating func releaseServingSlot(_ claim: ServingClaim) -> Bool {
        switch claim {
        case .session(let request):
            guard servingContentRequests.remove(request) != nil else { return false }
        case .turn(let id):
            guard servingTurns.remove(id) != nil else { return false }
            timers.cancel(.servingTurn(id))
        }
        guard let charge = servingCharges.removeValue(forKey: claim) else { return true }
        countAgainstRate(Double(charge.bytes) - charge.ahead)
        if charge.bytes > 0 {
            servedVolumes += 1
            servedVolumeBytes += Double(charge.bytes)
        }
        if charge.weight > 0, let pass = servingPasses[charge.account] {
            servingPasses[charge.account] = pass + (Double(charge.bytes) - charge.ahead) / charge.weight
        }
        return true
    }

    // MARK: - Turns the application takes

    /// Queues the application's own serving of `rootCID` with every other
    /// request; answers true once it holds a slot, which it keeps until
    /// `finishServingTurn`.
    mutating func takeServingTurn(_ id: RequestID, rootCID: String, requester: String) {
        guard isRunning else { return complete(id, .flag(false)) }
        if takeServingSlotOrWait(.turn(id), root: rootCID, peer: nil, requester: requester) {
            complete(id, .flag(true))
        } else {
            requests[id] = .servingTurn
        }
    }

    mutating func cancelServingTurn(_ id: RequestID) {
        removeServingTicket(.turn(id))
        complete(id, .flag(false))
    }

    mutating func finishServingTurn(_ id: RequestID, bytes: Int) {
        guard servingTurns.contains(id) else { return }
        recordServed(.turn(id), bytes: bytes)
        releaseServingSlot(.turn(id))
        dispatchServingSlots()
    }

    mutating func failServingQueue() {
        for (claim, _) in servingTickets.sorted(by: { $0.value.arrival < $1.value.arrival }) {
            if case .turn(let id) = claim { complete(id, .flag(false)) }
        }
        servingTickets.removeAll()
        waitingServingAccounts.removeAll()
        for id in servingTurns { timers.cancel(.servingTurn(id)) }
        servingTurns.removeAll()
        servingCharges.removeAll()
        servingPasses.removeAll()
        servingVirtualTime = 0
        servingShareVirtualTime = 0
        timers.cancel(.servingRate)
    }
}
