import Foundation

// MARK: - Stale connection watch
//
// mihomo has no idle timeout for proxied TCP, so sockets whose peer vanished during
// sleep stay in the table and pin their buffers (1039 of them had piled up when RSS
// reached 426 MB). Closing everything on wake would also drop live but quiet SSH,
// push and download connections, so a socket is condemned only after long silence:
// `armedSilent` following an interruption, or `alwaysSilent` without one.
// TCP only: mihomo ages out UDP itself, and a silent UDP flow is a normal QUIC idle.

struct StaleConnectionWatch {
    struct Row: Equatable {
        var firstSeen: Date
        var lastGrowth: Date
        var bytes: Int64
        var tcp: Bool
    }

    /// Silence that condemns a connection when an interruption armed the watch.
    ///
    /// Two hours exceeds the slowest keepalive a live socket may run: SSH ≤ 5 min,
    /// IMAP IDLE ~29 min, APNs and mobile TCP ~20–30 min. A tighter value would
    /// drop push channels.
    var armedSilent: TimeInterval = 2 * 3600
    /// How long after the arming event the armed track may act. Live sockets that were
    /// mid-flight reconnect inside this window; acting at once would race their retry.
    var armedGrace: TimeInterval = 5 * 60
    var alwaysSilent: TimeInterval = 12 * 3600

    // No minimum-age floor is needed: `lastGrowth` starts at first sight, so
    // silence is always ≤ age.

    private(set) var rows: [String: Row] = [:]

    private(set) var armedAt: Date?

    /// Feed one connection from one snapshot. `bytes` is the connection's
    /// monotonic upload+download total.
    mutating func observe(id: String, bytes: Int64, tcp: Bool, now: Date) {
        guard let row = rows[id] else {
            rows[id] = Row(firstSeen: now, lastGrowth: now, bytes: bytes, tcp: tcp)
            return
        }
        if bytes != row.bytes {
            rows[id] = Row(firstSeen: row.firstSeen, lastGrowth: now,
                           bytes: bytes, tcp: tcp)
        } else if tcp != row.tcp {
            // Same id with a different protocol is a decoder surprise, not a
            // real transition; trust the newer reading and keep the clock.
            rows[id] = Row(firstSeen: row.firstSeen, lastGrowth: row.lastGrowth,
                           bytes: bytes, tcp: tcp)
        }
    }

    /// Drop connections that left the table. This bounds `rows` to the live set. Do not
    /// add a size cap: it would reset the silence clock of dead connections, which would
    /// then never be reaped.
    mutating func reap(excluding liveIDs: Set<String>) {
        guard !rows.isEmpty else { return }
        rows = rows.filter { liveIDs.contains($0.key) }
    }

    /// Record that the network was interrupted (wake, or offline → online). Stays armed
    /// for the rest of the session.
    mutating func arm(now: Date) { armedAt = now }

    /// Longest-silent first, so a bounded batch closes the worst offenders.
    func candidates(now: Date) -> [String] {
        guard !rows.isEmpty else { return [] }
        let armed = armedAt
        var doomed: [(id: String, lastGrowth: Date)] = []
        for (id, row) in rows {
            guard row.tcp else { continue }
            let silent = now.timeIntervalSince(row.lastGrowth)
            let ungated = silent >= alwaysSilent
            let byArm: Bool
            if let a = armed {
                byArm = silent >= armedSilent
                    && now >= a.addingTimeInterval(armedGrace)
                    && row.firstSeen <= a
            } else {
                byArm = false
            }
            if ungated || byArm { doomed.append((id, row.lastGrowth)) }
        }
        return doomed.sorted { $0.lastGrowth < $1.lastGrowth }.map(\.id)
    }

    /// Forget rows whose close succeeded. Call after a successful DELETE, not before:
    /// a failed close must keep its silence clock so the next round retries it.
    mutating func forget(_ ids: some Sequence<String>) {
        for id in ids { rows[id] = nil }
    }

    var trackedCount: Int { rows.count }
}

// MARK: - Kernel memory guard policy
//
// Reads real RSS (`KernelRSS`), not mihomo's reported memory: that figure is Go heap
// inuse and can exceed residency (363 MB reported while 148 MB was resident, because
// macOS compressed the rest). Acts on connections first, because flushing caches does
// not free the memory held by dead sockets.
// There is deliberately no automatic kernel restart: it drops every connection and
// tears down TUN, so it stays a human decision.
struct KernelMemoryGuardPolicy {
    /// Reap stale connections at or above this RSS.
    ///
    /// 380 MB sits ~50 MB above the floor measured on a fresh kernel with TUN on
    /// (316–330 MB). A threshold below that floor engages on every boot, finds nothing
    /// to reap, and suspends the guard until RSS grows by `reArmGrowth`.
    var reapLimit: UInt64 = 380_000_000
    /// Additionally flush DNS + fake-ip caches. Above anything observed in the field, so
    /// it only runs when reaping has already failed.
    var flushLimit: UInt64 = 500_000_000
    /// Minimum spacing between actions; the snapshot loop that drives reaping
    /// runs every 1.5 s in the foreground.
    var interval: TimeInterval = 300
    var effectiveDrop: UInt64 = 20_000_000
    var ineffectiveLimit = 3
    var reArmGrowth: UInt64 = 64_000_000

    struct State: Equatable {
        var lastRun: Date = .distantPast
        var rssBeforeLastAction: UInt64 = 0
        var ineffectiveStreak: Int = 0
        var suspendedAt: UInt64?

        var isSuspended: Bool { suspendedAt != nil }
        init() {}
    }

    enum Action: Equatable {
        case skip
        case reap
        case reapAndFlush
    }

    enum Transition: Equatable {
        case none
        case engaged
        case suspended(afterActions: Int)
        case reArmed
        case recovered
    }

    struct Decision: Equatable {
        var action: Action
        var transition: Transition
    }

    func decide(rss: UInt64, now: Date, state: inout State) -> Decision {
        guard now.timeIntervalSince(state.lastRun) >= interval else {
            return Decision(action: .skip, transition: .none)
        }

        // Settle the previous verdict here so a rate-limited tick cannot inflate
        // the streak. Subtract on `before`: `rss + drop` could overflow.
        if state.rssBeforeLastAction > 0 {
            let before = state.rssBeforeLastAction
            let target = before > effectiveDrop ? before - effectiveDrop : 0
            if rss <= target {
                state.ineffectiveStreak = 0
            } else {
                state.ineffectiveStreak += 1
            }
            state.rssBeforeLastAction = 0
        }

        guard rss > reapLimit else {
            let wasEngaged = state.ineffectiveStreak > 0 || state.isSuspended
            state.ineffectiveStreak = 0
            state.suspendedAt = nil
            return Decision(action: .skip, transition: wasEngaged ? .recovered : .none)
        }

        if let suspended = state.suspendedAt {
            let grewEnough = rss > suspended && rss - suspended > reArmGrowth
            guard grewEnough else {
                return Decision(action: .skip, transition: .none)
            }
            state.suspendedAt = nil
            state.ineffectiveStreak = 0
            state.lastRun = now
            state.rssBeforeLastAction = rss
            return Decision(action: tier(rss: rss), transition: .reArmed)
        }

        if state.ineffectiveStreak >= ineffectiveLimit {
            state.suspendedAt = rss
            return Decision(action: .skip,
                            transition: .suspended(afterActions: state.ineffectiveStreak))
        }

        let engaging = state.ineffectiveStreak == 0
        state.lastRun = now
        state.rssBeforeLastAction = rss
        return Decision(action: tier(rss: rss), transition: engaging ? .engaged : .none)
    }

    private func tier(rss: UInt64) -> Action {
        rss >= flushLimit ? .reapAndFlush : .reap
    }
}
