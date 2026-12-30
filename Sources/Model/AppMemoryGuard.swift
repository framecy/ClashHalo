import Foundation

/// Decision logic for the App memory guard, kept free of `AppModel` so it can be tested.
/// `AppModel.enforceAppMemoryGuard()` applies the side effects.
///
/// If the memory is not in the caches the guard can shed, repeating the trim only thrashes them.
/// So after a few ineffective actions it suspends until the footprint shows genuinely new growth.
struct AppMemoryGuardPolicy {
    /// Below this, caches are left alone. Compared against **RSS**, not `phys_footprint`.
    ///
    /// Measured: ~146 MB idle plateau, 220–235 MB with system proxy on and active connections.
    /// The limit must clear that active-use ceiling, or the guard trips during normal operation.
    var softLimit: UInt64 = 260 * 1_000_000
    /// About 2.6× the measured idle plateau: something is genuinely wrong, so dropping the caches is
    /// cheaper than continued growth.
    var hardLimit: UInt64 = 380 * 1_000_000
    /// Callers tick every 1.5–3 s; without this spacing the guard would thrash caches while RSS sits
    /// just above `softLimit`.
    var interval: TimeInterval = 15

    var softKeepRows = 300

    /// Smallest drop that counts as effective. RSS wanders by a few MB on its own.
    var effectiveDrop: UInt64 = 10 * 1_000_000

    /// Ineffective actions tolerated before suspending: if several trims in a row do not move RSS,
    /// the memory is not in those caches.
    var ineffectiveLimit = 3

    /// Growth above the suspend-time RSS that re-arms the guard, so a real leak cannot hide behind
    /// the suspension.
    var reArmGrowth: UInt64 = 50 * 1_000_000

    enum Action: Equatable {
        case skip
        /// Keeps the visible table populated.
        case soft(keepRows: Int)
        /// `includingBookkeeping` also drops the diffing state (`prevConnBytes` / `activeConnsSet`),
        /// which is only safe when nothing on screen can go blank.
        case hard(includingBookkeeping: Bool)
    }

    /// Plain data, so the give-up/re-arm cycle can be tested without a real process.
    struct State: Equatable {
        var lastRun: Date = .distantPast
        /// RSS sampled before the last action, awaiting its verdict; zero when none is outstanding.
        var rssBeforeLastAction: UInt64 = 0
        var ineffectiveStreak: Int = 0
        var suspendedAt: UInt64?

        var isSuspended: Bool { suspendedAt != nil }

        init() {}
    }

    /// Callers log transitions only; one line per action would flood the log.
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

    /// - Parameter rss: must be RSS, not `phys_footprint`; every threshold is calibrated against RSS.
    func decide(rss: UInt64,
                uiVisible: Bool,
                now: Date,
                state: inout State) -> Decision {
        // The rate limit must apply to every tier, or an RSS parked above `hardLimit` would clear caches
        // on every tick.
        guard now.timeIntervalSince(state.lastRun) >= interval else {
            return Decision(action: .skip, transition: .none)
        }

        // Did the previous action achieve anything? Settled exactly once per
        // action, here, so a rate-limited tick cannot inflate the streak.
        if state.rssBeforeLastAction > 0 {
            let before = state.rssBeforeLastAction
            // Subtract instead of `rss + drop`, so a pathological RSS cannot overflow.
            let target = before > effectiveDrop ? before - effectiveDrop : 0
            if rss <= target {
                state.ineffectiveStreak = 0
            } else {
                state.ineffectiveStreak += 1
            }
            state.rssBeforeLastAction = 0
        }

        // Healthy again: forget the whole episode, including a suspension.
        guard rss > softLimit else {
            let wasEngaged = state.ineffectiveStreak > 0 || state.isSuspended
            state.ineffectiveStreak = 0
            state.suspendedAt = nil
            return Decision(action: .skip,
                            transition: wasEngaged ? .recovered : .none)
        }

        // Suspended: only genuinely new growth re-arms the guard.
        if let suspended = state.suspendedAt {
            // Compare the difference: `suspended &+ reArmGrowth` could wrap and re-arm forever.
            let grewEnough = rss > suspended && rss - suspended > reArmGrowth
            guard grewEnough else {
                return Decision(action: .skip, transition: .none)
            }
            state.suspendedAt = nil
            state.ineffectiveStreak = 0
            state.lastRun = now
            state.rssBeforeLastAction = rss
            return Decision(action: tier(rss: rss, uiVisible: uiVisible),
                            transition: .reArmed)
        }

        if state.ineffectiveStreak >= ineffectiveLimit {
            state.suspendedAt = rss
            return Decision(action: .skip,
                            transition: .suspended(afterActions: state.ineffectiveStreak))
        }

        let engaging = state.ineffectiveStreak == 0
        state.lastRun = now
        state.rssBeforeLastAction = rss
        return Decision(action: tier(rss: rss, uiVisible: uiVisible),
                        transition: engaging ? .engaged : .none)
    }

    private func tier(rss: UInt64, uiVisible: Bool) -> Action {
        // Nothing visible can flicker, and the bookkeeping is pure overhead until the window comes back.
        if !uiVisible { return .hard(includingBookkeeping: true) }
        if rss > hardLimit { return .hard(includingBookkeeping: false) }
        return .soft(keepRows: softKeepRows)
    }
}
