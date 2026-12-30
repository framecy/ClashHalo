import Foundation

// MARK: - Coexistence provenance
//
// Which `route-exclude-address` / `fake-ip-filter` entries this app injected, and therefore
// which ones it may take back. Record what was added, not what was wanted: claiming the whole
// plan would relabel the user's own entries as ours, and the next teardown would delete them.
//
// Kept out of `Coexistence` so the tests can compile it without SwiftUI.

public enum CoexistenceProvenance {
    private static let provenanceKeyPrefix = "coexistence.injected."

    /// Merges `desired` into `existing`, drops entries this app injected earlier that are no longer
    /// wanted, and never touches entries the user wrote. Without the withdrawal, a disconnected
    /// VPN's prefixes would bypass the proxy forever.
    ///
    /// Computing a merge does not claim the entries were applied: call `commitProvenance` only after
    /// the kernel accepted them.
    static func mergePreservingUserEntries(field: String,
                                           desired: [String],
                                           in existing: [String]) -> [String] {
        let previouslyInjected = Set(injectedRecord(field))
        // Anything we did not inject is the user's. A protective exclusion is never dropped, whatever
        // the record says.
        let userOwned = existing.filter {
            !previouslyInjected.contains($0) || isProtectiveExclusion($0)
        }
        return Array(Set(userOwned + desired)).sorted()
    }

    /// A link-only exclusion (such as `224.0.0.0/4`) that must survive every withdrawal, even if the
    /// record wrongly claims it as ours. Keeping an unneeded one costs nothing; dropping one lets
    /// mihomo's auto-route swallow multicast and breaks the local segment.
    static func isProtectiveExclusion(_ cidr: String) -> Bool {
        PeerRouteGuard.linkOnlyPrefixes.contains { RouteTable.overlaps(cidr, $0) }
    }

    /// The part of `desired` that was not already in `existingBefore`: the only entries this
    /// injection may ever withdraw. The plan can coincide with hand-written entries, for example
    /// Tailscale's `100.64.0.0/10`. Claiming those would delete them at teardown and send Tailscale
    /// traffic into the wrong tunnel.
    static func newlyInjected(desired: [String], existingBefore: [String]) -> [String] {
        let had = Set(existingBefore)
        return desired.filter { !had.contains($0) }.sorted()
    }

    static func injectedRecord(_ field: String) -> [String] {
        UserDefaults.standard.stringArray(forKey: provenanceKeyPrefix + field) ?? []
    }

    /// Call only after a confirmed apply.
    static func commitProvenance(field: String, injected: [String]) {
        UserDefaults.standard.set(injected.sorted(), forKey: provenanceKeyPrefix + field)
    }

    /// The record to store after a confirmed apply: `(previous ∪ newlyAdded) ∩ desired`.
    ///
    /// Do not commit `newlyInjected` alone. On the second apply it is empty because our entries are
    /// already live, so the record would be wiped and those entries could never be withdrawn.
    /// Entries that left `desired` must leave the record too, since they were just withdrawn.
    static func nextRecord(previous: [String], newlyAdded: [String], desired: [String]) -> [String] {
        Array(Set(previous + newlyAdded).intersection(Set(desired))).sorted()
    }

    /// `existing` without the entries we injected. This does not clear the record: clearing it
    /// without removing the entries would promote them to user-owned forever.
    static func withdraw(field: String, from existing: [String]) -> [String] {
        let injected = Set(injectedRecord(field))
        return existing
            .filter { !injected.contains($0) || isProtectiveExclusion($0) }
            .sorted()
    }

    // MARK: Resolver identity (fingerprint normalization)

    /// Resolver identity for fingerprints: each `<server>#<iface>` reduced to its address, deduped
    /// and sorted.
    ///
    /// 睡眠唤醒或隧道重建会让同一个对端的 utun 换号。后缀若进指纹，每次换号都会触发整块 `tun` PATCH，
    /// 重建 TUN 并断开在途连接，而 mihomo 忽略运行时 `dns` PATCH，修不了接口绑定。
    /// 去重是因为换号期间新旧两个接口可能同时被检测到。
    static func resolverIdentity(_ resolvers: [String]) -> [String] {
        Array(Set(resolvers.map { entry -> String in
            // `first ??` 防御空串：`"".split` 得到空数组，直接下标会崩溃。
            String(entry.split(separator: "#", maxSplits: 1).first ?? Substring(entry))
        })).sorted()
    }
}
