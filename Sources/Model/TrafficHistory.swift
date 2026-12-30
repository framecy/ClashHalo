import Foundation
import Combine
import SwiftUI

// MARK: - Single traffic classification source

/// Terminal outbound action inferred from mihomo's `chains` array; `chains[0]`
/// is the leaf outbound. Must match the exact name: a substring match would
/// count `DIRECT-HK` as DIRECT.
enum TrafficAction: String, Equatable {
    case direct, proxy, reject, rejectDrop, pass
}

enum TrafficCategory: String, Equatable {
    case direct, proxy, reject
}

enum TrafficClassifier {
    static func action(chains: [String]) -> TrafficAction {
        guard let leaf = chains.first else { return .proxy }
        switch leaf {
        case "DIRECT": return .direct
        case "REJECT": return .reject
        case "REJECT-DROP": return .rejectDrop
        case "PASS": return .pass
        default: return .proxy
        }
    }

    /// `PASS` has no terminal outbound of its own; it is counted as proxy rather
    /// than silently dropped.
    static func category(chains: [String]) -> TrafficCategory {
        switch action(chains: chains) {
        case .direct: return .direct
        case .reject, .rejectDrop: return .reject
        case .proxy, .pass: return .proxy
        }
    }
}

/// One tick's ledger after reconciling mihomo's global counters with
/// per-connection deltas. Short-lived connections that vanish between two
/// snapshots stay in `unattributed`, so the day total never loses bytes.
struct TrafficTickTotals: Equatable {
    var direct = 0.0
    var proxy = 0.0
    var reject = 0.0
    var unattributed = 0.0
    var down = 0.0
    var rejectCount = 0

    var total: Double { direct + proxy + reject + unattributed }
}

enum TrafficLedger {
    static func reconcile(totalDelta: Double, direct: Double, proxy: Double, reject: Double,
                          down: Double, rejectCount: Int) -> TrafficTickTotals {
        let total = max(0, totalDelta)
        let classified = max(0, direct) + max(0, proxy) + max(0, reject)
        var out = TrafficTickTotals()
        out.direct = max(0, direct)
        out.proxy = max(0, proxy)
        out.reject = max(0, reject)
        out.unattributed = max(0, total - classified)
        out.down = max(0, down)
        out.rejectCount = max(0, rejectCount)
        return out
    }
}

@MainActor final class TrafficHistory: ObservableObject {
    struct Day: Codable {
        var direct = 0.0, proxy = 0.0, reject = 0.0
        /// Bytes in the `/connections` totals that could not be attributed to a live
        /// connection.
        var unattributed = 0.0
        var rejectCount: Int? = nil
        var version: Int? = nil
        var hourlyDown = [Double](repeating: 0, count: 24)
        var total: Double { direct + proxy + reject + unattributed }

        enum CodingKeys: String, CodingKey {
            case direct, proxy, reject, unattributed, rejectCount, version, hourlyDown
        }

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            direct = try c.decodeIfPresent(Double.self, forKey: .direct) ?? 0
            proxy = try c.decodeIfPresent(Double.self, forKey: .proxy) ?? 0
            reject = try c.decodeIfPresent(Double.self, forKey: .reject) ?? 0
            unattributed = try c.decodeIfPresent(Double.self, forKey: .unattributed) ?? 0
            rejectCount = try c.decodeIfPresent(Int.self, forKey: .rejectCount)
            version = try c.decodeIfPresent(Int.self, forKey: .version)
            let hours = try c.decodeIfPresent([Double].self, forKey: .hourlyDown) ?? []
            hourlyDown = [Double](repeating: 0, count: 24)
            for i in 0..<min(24, hours.count) { hourlyDown[i] = hours[i] }
        }
    }
    @Published var days: [String: Day] = [:]   // key "yyyy-MM-dd"

    private let path = NSHomeDirectory() + "/Library/Application Support/ClashHalo/traffic-history.json"
    private var dirty = false
    private var lastSave = Date.distantPast

    private static let dayDF: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// `dayDF.string(from:)` is not cheap and the key is needed on every read and
    /// write of the hot path, so cache it until the calendar day rolls over.
    private var cachedDayKey = ""
    private var cachedDayStart = Date.distantPast
    private var todayKey: String {
        let now = Date()
        // 用日历日界而不是固定 86400s：DST 切换日一天是 23/25 小时。
        let start = Calendar.current.startOfDay(for: now)
        if start != cachedDayStart {
            cachedDayStart = start
            cachedDayKey = Self.dayDF.string(from: now)
        }
        return cachedDayKey
    }

    func load() {
        if let data = FileManager.default.contents(atPath: path),
           let d = try? JSONDecoder().decode([String: Day].self, from: data) {
            let cutoff = Calendar.current.date(byAdding: .day, value: -60, to: Date())!
            days = d.filter { (Self.dayDF.date(from: $0.key) ?? .distantPast) >= cutoff }
        }
    }

    /// One tick's totals in a single write. Do not call this once per connection:
    /// each call copies the whole `Day` and emits an `objectWillChange`.
    func recordBatch(direct: Double, proxy: Double, reject: Double,
                     unattributed: Double = 0, down: Double, hour: Int,
                     rejectCount: Int = 0) {
        guard direct > 0 || proxy > 0 || reject > 0 || unattributed > 0
                || down > 0 || rejectCount > 0 else { return }
        let key = todayKey
        var day = days[key] ?? Day()
        day.direct += direct
        day.proxy += proxy
        day.reject += reject
        day.unattributed += unattributed
        day.rejectCount = (day.rejectCount ?? 0) + rejectCount
        day.version = 2
        if hour >= 0 && hour < 24 { day.hourlyDown[hour] += down }
        days[key] = day
        dirty = true
    }

    func flushIfNeeded() {
        guard dirty, Date().timeIntervalSince(lastSave) > 5 else { return }
        save()
    }
    func save() {
        dirty = false; lastSave = Date()
        let cutoff = Calendar.current.date(byAdding: .day, value: -60, to: Date())!
        days = days.filter { (Self.dayDF.date(from: $0.key) ?? .distantPast) >= cutoff }
        // Atomic: a torn file makes load() silently drop the whole 60-day history.
        if let data = try? JSONEncoder().encode(days) {
            try? data.write(to: URL(fileURLWithPath: path), options: [.atomic])
        }
    }

    var today: Day { days[todayKey] ?? Day() }

    var last7Days: Day {
        let cal = Calendar.current
        let now = Date()
        var result = Day()
        for i in 0..<7 {
            if let date = cal.date(byAdding: .day, value: -i, to: now) {
                let key = Self.dayDF.string(from: date)
                if let d = days[key] {
                    result.direct += d.direct
                    result.proxy += d.proxy
                    result.reject += d.reject
                    result.unattributed += d.unattributed
                    result.rejectCount = (result.rejectCount ?? 0) + (d.rejectCount ?? 0)
                    for j in 0..<24 { result.hourlyDown[j] += d.hourlyDown[j] }
                }
            }
        }
        return result
    }

    var last30Days: Day {
        let cal = Calendar.current
        let now = Date()
        var result = Day()
        for i in 0..<30 {
            if let date = cal.date(byAdding: .day, value: -i, to: now) {
                let key = Self.dayDF.string(from: date)
                if let d = days[key] {
                    result.direct += d.direct
                    result.proxy += d.proxy
                    result.reject += d.reject
                    result.unattributed += d.unattributed
                    result.rejectCount = (result.rejectCount ?? 0) + (d.rejectCount ?? 0)
                    for j in 0..<24 { result.hourlyDown[j] += d.hourlyDown[j] }
                }
            }
        }
        return result
    }

    var month: Day {
        let prefix = String(todayKey.prefix(7))
        var m = Day()
        for (k, d) in days where k.hasPrefix(prefix) {
            m.direct += d.direct; m.proxy += d.proxy; m.reject += d.reject
            m.unattributed += d.unattributed
            m.rejectCount = (m.rejectCount ?? 0) + (d.rejectCount ?? 0)
            for i in 0..<24 { m.hourlyDown[i] += d.hourlyDown[i] }
        }
        return m
    }
    var monthDailyTotals: [Double] {
        let prefix = String(todayKey.prefix(7))
        return days.filter { $0.key.hasPrefix(prefix) }.sorted { $0.key < $1.key }.map { $0.value.total }
    }

    var last7DaysTotals: [Double] {
        let cal = Calendar.current
        let now = Date()
        return (0..<7).reversed().compactMap { i in
            guard let date = cal.date(byAdding: .day, value: -i, to: now) else { return 0 }
            return days[Self.dayDF.string(from: date)]?.total ?? 0
        }
    }

    var last30DaysTotals: [Double] {
        let cal = Calendar.current
        let now = Date()
        return (0..<30).reversed().compactMap { i in
            guard let date = cal.date(byAdding: .day, value: -i, to: now) else { return 0 }
            return days[Self.dayDF.string(from: date)]?.total ?? 0
        }
    }
}
