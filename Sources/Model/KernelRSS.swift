import Foundation

// MARK: - Kernel resident memory
//
// The kernel runs as root, so `proc_pid_rusage` and `proc_pidinfo` return EPERM
// here. `ps` reads the size without privilege.
//
// This is a fork, not a syscall: callers keep it off the snapshot path and
// cache the result.
enum KernelRSS {
    /// Must stay identical to `EngineControl.managedKernels`' suffix. A foreign
    /// `mihomo` elsewhere on disk must not be measured, let alone reaped.
    static let kernelPathSuffix = "/Library/Application Support/ClashHalo/bin/mihomo"

    nonisolated static func read() async -> Int64? {
        await withCheckedContinuation { (cont: CheckedContinuation<Int64?, Never>) in
            DispatchQueue.global(qos: .utility).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/ps")
                p.arguments = ["-axww", "-o", "pid=,uid=,rss=,comm="]
                let out = Pipe()
                p.standardOutput = out
                p.standardError = Pipe()
                guard (try? p.run()) != nil else { cont.resume(returning: nil); return }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()

                // `ps -o rss` reports KB, not bytes.
                var largest: Int64 = -1
                for row in String(data: data, encoding: .utf8)?.split(separator: "\n") ?? [] {
                    // The path lives under "Application Support", so the last column
                    // contains spaces and must be the whole remainder.
                    var rest = row.drop { $0 == " " }
                    guard let pidEnd = rest.firstIndex(of: " ") else { continue }
                    rest = rest[pidEnd...].drop { $0 == " " }
                    guard let uidEnd = rest.firstIndex(of: " ") else { continue }
                    rest = rest[uidEnd...].drop { $0 == " " }
                    guard let rssEnd = rest.firstIndex(of: " "),
                          let kb = Int64(rest[..<rssEnd]) else { continue }
                    let comm = String(rest[rssEnd...].drop { $0 == " " })
                    // Suffix as well as equality: `ps` can report the firmlinked
                    // `/System/Volumes/Data/Users/...` form of a home path.
                    guard comm.hasSuffix(kernelPathSuffix) else { continue }
                    if kb > largest { largest = kb }
                }
                cont.resume(returning: largest >= 0 ? largest * 1024 : nil)
            }
        }
    }
}

// MARK: - Kernel liveness
//
// Root kernels report their exit to the helper's log, not to the app, so the
// app looks the process up itself. Matches the same path suffix as
// `KernelRSS.read`, so "which mihomo is mine" has one answer.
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

    nonisolated static func pid(pathSuffix: String = KernelRSS.kernelPathSuffix) -> Int32? {
        lookup(pathSuffix: pathSuffix).pid
    }

    /// Unlike `proc_pidinfo`'s resident size, `proc_pidpath` works on another uid's
    /// process, so this sees the root kernel too.
    nonisolated static func lookup(pathSuffix: String = KernelRSS.kernelPathSuffix) -> Lookup {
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
        for i in 0..<count {
            let pid = procs[i].kp_proc.p_pid
            guard pid > 0 else { continue }
            let comm = withUnsafeBytes(of: procs[i].kp_proc.p_comm) { raw -> String in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard comm.contains("mihomo") else { continue }
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let n = proc_pidpath(pid, &path, UInt32(path.count))
            guard n > 0 else { continue }
            if String(cString: path).hasSuffix(pathSuffix) { return .running(pid) }
        }
        return .notRunning
    }
}

/// 判断内核是不是「见过之后消失」。
struct KernelLivenessTracker {
    private var lastSeen: Int32?

    /// 返回刚刚消失的内核 pid；其余情况返回 nil。App 启动、内核切换、TUN 重建期间进程
    /// 本来就不存在，所以没见过就不算消失。
    mutating func observe(_ lookup: KernelProcessProbe.Lookup) -> Int32? {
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
