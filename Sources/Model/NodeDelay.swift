import Foundation

/// Explicit latency lifecycle. A failed probe must never leave the previous
/// green value on screen as if it were current.
enum DelayState: String, Equatable, Codable {
    case untested, testing, ok, timeout, error, stale
}

enum DelayFailure: Equatable {
    case timeout
    case error(String)
}

/// Pure state machine shared by proxy refresh, probing and the UI.
struct DelayStateMachine: Equatable {
    var state: DelayState = .untested
    var delay: Int = 0
    var lastKnownDelay: Int? = nil
    var lastTestedAt: Date? = nil
    var lastError: String? = nil
    /// Recent successful delays (oldest → newest), capped for a compact sparkline.
    var history: [Int] = []
    /// 0 = no automatic retry consumed; 1 = the one retry is in flight.
    var retries = 0

    init(delay: Int = 0) {
        applyCompatibilityDelay(delay)
    }

    /// Legacy `delay` field bridge: >0 = ok, -2 = peer-only sentinel, 0 = untested.
    mutating func applyCompatibilityDelay(_ value: Int) {
        delay = value
        if value == -2 {
            state = .ok
            lastKnownDelay = -2
        } else if value > 0 {
            state = .ok
            lastKnownDelay = value
        } else {
            state = .untested
        }
    }

    mutating func beginTest(now: Date = Date()) {
        state = .testing
        delay = 0
        lastError = nil
        retries = 0
    }

    mutating func succeed(_ ms: Int, now: Date = Date()) {
        delay = ms
        lastKnownDelay = ms
        history.append(ms)
        if history.count > 20 { history.removeFirst(history.count - 20) }
        lastTestedAt = now
        lastError = nil
        retries = 0
        state = .ok
    }

    /// Returns true when the caller should perform the one automatic retry.
    /// A first timeout/error is not declared final yet; the second one is.
    @discardableResult
    mutating func fail(_ failure: DelayFailure, now: Date = Date(), allowRetry: Bool = true) -> Bool {
        if allowRetry && retries == 0 {
            retries = 1
            state = .testing
            delay = 0
            return true
        }
        delay = 0
        retries = 0
        lastTestedAt = now
        switch failure {
        case .timeout:
            state = .timeout
            lastError = "超时"
        case .error(let message):
            state = .error
            lastError = message
        }
        return false
    }

    mutating func setPeerOnly() {
        delay = -2
        lastKnownDelay = -2
        state = .ok
        lastError = nil
        retries = 0
    }

    mutating func markStale(now: Date = Date(), maxAge: TimeInterval = 300) {
        guard state == .ok, delay > 0, let last = lastTestedAt,
              now.timeIntervalSince(last) > maxAge else { return }
        state = .stale
        delay = 0
    }

    var isAvailable: Bool {
        state == .ok && (delay > 0 || delay == -2)
    }

    var statusText: String {
        switch state {
        case .untested: return "未测"
        case .testing: return "测速中"
        case .ok: return delay == -2 ? "对等" : "正常"
        case .timeout: return "超时"
        case .error: return "错误"
        case .stale: return "过期"
        }
    }
}
