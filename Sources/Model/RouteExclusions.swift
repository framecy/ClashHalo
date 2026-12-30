import Foundation

// MARK: - route-exclude-address 的多源合并
//
// 所有排除源（共存对端、用户采纳的直连网段）必须在这里合并后只 commit 一次。
// 归属记录只有一份：各源各自 commit 会互相覆盖，丢失的条目会被当成用户手写，再也撤不回来。

public struct RouteExclusionSources: Equatable {
    /// 对端隧道声明的网段，不能让 auto-route 吞掉。
    public var peer: [String]
    /// 用户采纳的 IP 型 DIRECT 网段。
    public var direct: [String]

    public init(peer: [String] = [], direct: [String] = []) {
        self.peer = peer; self.direct = direct
    }

    public var desired: [String] { Array(Set(peer + direct)).sorted() }
    public var isEmpty: Bool { peer.isEmpty && direct.isEmpty }
}

public enum RouteExclusionMerge {
    /// - `merged`：写进 PATCH 的完整列表，用户手写的条目原样保留。
    /// - `injected`：只包含本次新增的条目。
    /// - `record`：PATCH 成功后要 commit 的归属记录。
    public static func merge(sources: RouteExclusionSources,
                             existing: [String],
                             field: String = "route-exclude-address")
        -> (merged: [String], injected: [String], record: [String]) {
        let desired = sources.desired
        let merged = CoexistenceProvenance.mergePreservingUserEntries(
            field: field, desired: desired, in: existing)
        let injected = CoexistenceProvenance.newlyInjected(desired: desired, existingBefore: existing)
        // 不能只记 newlyAdded：第二次合并时上一次的条目已在 existing 里，认领会被抹掉，
        // 条目从此变成「用户手写」，再也撤不回来。
        let record = CoexistenceProvenance.nextRecord(
            previous: CoexistenceProvenance.injectedRecord(field),
            newlyAdded: injected,
            desired: desired)
        return (merged, injected, record)
    }

    /// TUN 关闭时该保留的清单：撤回我们注入过的，用户手写的原样留下。
    public static func withdraw(existing: [String],
                                field: String = "route-exclude-address") -> [String] {
        CoexistenceProvenance.withdraw(field: field, from: existing)
    }
}
