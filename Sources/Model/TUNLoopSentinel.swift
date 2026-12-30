import Foundation

// MARK: - TUN self-loop sentinel
// Detects a tunnel re-injecting its own DIRECT output as downlink: one connection grows at
// ~104 MB/s while the physical NIC stands still. Per connection, all of these must hold: the
// chain is DIRECT, total upload is near zero (real traffic always acknowledges), and download
// grows by ≥ 25 MB per tick for several ticks in a row (a single fat tick is only a burst).
// The sentinel only proposes recovery; `handleTUNLoopTrip` confirms it with `route -n get`.

struct TUNLoopTrip: Equatable {
    let connID: String
    let host: String
    let destinationIP: String
    let phantomBytes: Int64
    let ticks: Int
}

struct TUNLoopSentinel {
    var minTickDownBytes: Int64 = 25_000_000
    /// Ceiling for the connection's TOTAL upload; the client side of a looping connection is silent.
    var maxSilentUploadBytes: Int64 = 2_000_000
    var requiredTicks: Int = 6

    private struct Watch {
        var ticks: Int = 0
        var host: String = ""
        var dstIP: String = ""
        var phantom: Int64 = 0
    }
    private var watched: [String: Watch] = [:]

    /// Feed one connection of one snapshot. Emits a trip at most once per connection.
    /// The driver must call `reap(excluding:)` once per tick, or watches of vanished connections
    /// accumulate.
    mutating func observe(id: String, chains: [String], host: String, destinationIP: String,
                          tickDownBytes: Int64, totalUploadBytes: Int64) -> TUNLoopTrip? {
        guard chains.contains("DIRECT"),
              tickDownBytes >= minTickDownBytes,
              totalUploadBytes <= maxSilentUploadBytes else {
            watched.removeValue(forKey: id)
            return nil
        }
        var w = watched[id] ?? Watch()
        w.ticks += 1
        if !host.isEmpty { w.host = host }
        if !destinationIP.isEmpty { w.dstIP = destinationIP }
        w.phantom += tickDownBytes
        if w.ticks >= requiredTicks {
            watched.removeValue(forKey: id)
            return TUNLoopTrip(connID: id, host: w.host.isEmpty ? "?" : w.host,
                               destinationIP: w.dstIP, phantomBytes: w.phantom, ticks: w.ticks)
        }
        watched[id] = w
        // Bounded memory: a candidate storm keeps the biggest offenders.
        if watched.count > 64 {
            watched = Dictionary(watched.sorted { $0.value.phantom > $1.value.phantom }.prefix(32).map { ($0.key, $0.value) },
                                 uniquingKeysWith: { a, _ in a })
        }
        return nil
    }

    /// Drop watches whose connection disappeared from the latest snapshot.
    mutating func reap(excluding liveIDs: Set<String>) {
        guard !watched.isEmpty else { return }
        watched = watched.filter { liveIDs.contains($0.key) }
    }

    mutating func reset() { watched.removeAll(keepingCapacity: true) }

    var watchedCount: Int { watched.count }
}
