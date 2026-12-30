import Foundation

/// 把并发的刷新请求合并到同一轮执行。
/// 刷新过程内部再次请求刷新时直接就地执行一次：等待自己所在的那一轮会永久卡死，
/// 并让之后所有等待刷新的操作（含持有内核锁的开关）一起挂住。
@MainActor final class RefreshCoalescer {
    private struct Scope { let round: UUID; let nested: Bool }
    @TaskLocal private static var scope: Scope?

    private var inflight: Task<Void, Never>?
    private var round: UUID?

    func run(_ body: @escaping @MainActor () async -> Void) async {
        // 只认仍在进行的这一轮：派生出去的长期任务会继承作用域，但那一轮早已结束。
        if let scope = Self.scope, scope.round == round {
            guard !scope.nested else { return }
            await Self.$scope.withValue(Scope(round: scope.round, nested: true)) { await body() }
            return
        }
        if let inflight {
            await inflight.value
            return
        }
        let id = UUID()
        round = id
        let task = Task { @MainActor in
            await Self.$scope.withValue(Scope(round: id, nested: false)) { await body() }
            self.inflight = nil
            self.round = nil
        }
        inflight = task
        await task.value
    }

    /// 从刷新过程中派生、但不属于这一轮的后台工作：其中的刷新请求照常排队。
    static func detachedFromRefresh(_ operation: @escaping @MainActor () async -> Void) {
        $scope.withValue(nil) { _ = Task { @MainActor in await operation() } }
    }
}
