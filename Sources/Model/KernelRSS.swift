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
    /// pid of the managed kernel, or nil when it is not running.
    /// Unlike `proc_pidinfo`'s resident size, `proc_pidpath` works on another uid's
    /// process, so this sees the root kernel too.
    nonisolated static func pid(pathSuffix: String = KernelRSS.kernelPathSuffix) -> Int32? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        let stride = MemoryLayout<kinfo_proc>.stride
        guard stride > 0 else { return nil }
        // +16 absorbs processes spawned between the two sysctl calls.
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 16)
        size = procs.count * stride
        guard sysctl(&mib, u_int(mib.count), &procs, &size, nil, 0) == 0 else { return nil }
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
            if String(cString: path).hasSuffix(pathSuffix) { return pid }
        }
        return nil
    }
}
