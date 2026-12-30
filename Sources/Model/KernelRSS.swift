import Foundation

// MARK: - Kernel resident memory
//
// The kernel runs as root, so `proc_pid_rusage` and `proc_pidinfo` return EPERM
// here. `ps` reads the size without privilege.
//
// This is a fork, not a syscall: callers keep it off the snapshot path and
// cache the result.
enum KernelRSS {
    nonisolated static func read() async -> Int64? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                cont.resume(returning: KernelProcessTable.snapshot().flatMap(largest))
            }
        }
    }

    /// The largest one, because an old kernel can still be exiting while its
    /// replacement starts. nil when no kernel of ours is running.
    nonisolated static func largest(in table: [KernelProcessTable.Entry]) -> Int64? {
        KernelProcessTable.managed(in: table).map(\.residentBytes).max()
    }
}

// MARK: - Kernel liveness
//
// Root kernels report their exit to the helper's log, not to the app, so the
// app looks the process up itself.
enum KernelProcessProbe {
    /// 「没有运行」和「查询失败」必须分开：把后者当成内核退出会误触发 DNS 回滚和重连。
    enum Lookup: Equatable {
        case running(Int32)
        case notRunning
        case unavailable

        var pid: Int32? {
            if case .running(let pid) = self { return pid }
            return nil
        }
    }

    nonisolated static func pid(
        matching isOurs: (String) -> Bool = KernelProcessTable.isManagedKernel) -> Int32? {
        lookup(matching: isOurs).pid
    }

    /// Unlike `proc_pidinfo`'s resident size, `proc_pidpath` works on another uid's
    /// process, so this sees the root kernel too.
    nonisolated static func lookup(
        matching isOurs: (String) -> Bool = KernelProcessTable.isManagedKernel) -> Lookup {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return .unavailable }
        let stride = MemoryLayout<kinfo_proc>.stride
        guard stride > 0 else { return .unavailable }
        // +16 absorbs processes spawned between the two sysctl calls.
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 16)
        size = procs.count * stride
        guard sysctl(&mib, u_int(mib.count), &procs, &size, nil, 0) == 0 else { return .unavailable }
        let count = min(procs.count, size / stride)
        var unidentified = false
        for i in 0..<count {
            let pid = procs[i].kp_proc.p_pid
            guard pid > 0, procs[i].kp_proc.p_stat != SZOMB else { continue }
            let comm = withUnsafeBytes(of: procs[i].kp_proc.p_comm) { raw -> String in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard comm.contains("mihomo") else { continue }
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let n = proc_pidpath(pid, &path, UInt32(path.count))
            guard n > 0 else {
                // 可执行文件在运行中被替换或删除后查不到路径，但进程还活着，
                // 不能据此判定内核已退出。ESRCH 才是进程真的没了。
                if errno != ESRCH { unidentified = true }
                continue
            }
            if isOurs(String(cString: path)) { return .running(pid) }
        }
        return unidentified ? .unavailable : .notRunning
    }
}

/// 判断内核是不是「见过之后消失」。
struct KernelLivenessTracker {
    private var lastSeen: Int32?
    private var deliberateStops = 0

    /// 用户停止、重启、切换内核时进程也会消失，那不是意外退出。这些流程不一定持有
    /// `engine.isBusy`（切换内核就没有），所以由停止动作自己标记，可以嵌套。
    mutating func deliberateStopBegan() {
        deliberateStops += 1
        lastSeen = nil
    }

    mutating func deliberateStopEnded() {
        deliberateStops = max(0, deliberateStops - 1)
        lastSeen = nil
    }

    /// 返回刚刚消失的内核 pid；其余情况返回 nil。App 启动、内核切换、TUN 重建期间进程
    /// 本来就不存在，所以没见过就不算消失。
    mutating func observe(_ lookup: KernelProcessProbe.Lookup) -> Int32? {
        guard deliberateStops == 0 else { return nil }
        switch lookup {
        case .running(let pid):
            lastSeen = pid
            return nil
        case .unavailable:
            return nil
        case .notRunning:
            defer { lastSeen = nil }
            return lastSeen
        }
    }

    mutating func reset() { lastSeen = nil }
}
