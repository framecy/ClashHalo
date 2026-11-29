import Foundation

// MARK: - Kernel resident memory
//
// The kernel runs as root (single-identity rule, v1.1.7), so the obvious API
// is unavailable: `proc_pid_rusage` and `proc_pidinfo` both return EPERM when
// the caller is not root and not the target's uid — verified against the live
// kernel on 2026-09-28 (`v2 rc=-1 errno=1`). Reading it from the helper would
// work but means a new XPC method and a forced `kSharedHelperVersion` bump for
// a number that is purely diagnostic.
//
// `ps` reads it without privilege, through the kernel's process table rather
// than the target's task port, and the app already shells out to `ps` for
// exactly this question — `EngineControl.managedKernels(at:)` enumerates the
// managed kernel by full executable path. Same command shape, same suffix
// match, one extra column, so the identification rules cannot drift apart
// between "which mihomo is mine" and "how much memory does it hold".
//
// This is a fork, not a syscall: callers keep it off the snapshot path and
// cache the result. See `AppModel.sampleKernelMemory()`.
enum KernelRSS {
    /// Kept identical to `EngineControl.managedKernels`' suffix. A foreign
    /// `mihomo` elsewhere on disk must not be measured, let alone reaped.
    static let kernelPathSuffix = "/Library/Application Support/ClashHalo/bin/mihomo"

    /// Resident bytes of the managed kernel, or nil when it is not running.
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

                // KB, not bytes: that is the unit `ps -o rss` reports.
                var largest: Int64 = -1
                for row in String(data: data, encoding: .utf8)?.split(separator: "\n") ?? [] {
                    // Hand-parsed for the same reason `managedKernels` is: the
                    // path lives under "Application Support", so the last
                    // column contains spaces and must be the whole remainder.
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
// Root kernels report their exit to the helper's log, not to the app: the XPC
// protocol has no state method (`HelperProtocol`), and adding one would force
// a `kSharedHelperVersion` bump plus a user-authorized helper upgrade just to
// learn a pid. The app's previous knowledge came from a 3 s API probe or a
// failed connection snapshot — seconds during which `198.18.0.0` was still the
// system resolver while the fake-ip gateway behind it was gone.
//
// This reads the process table directly (`sysctl KERN_PROC_ALL` + `proc_pidpath`,
// both syscalls, no fork) and matches the same path suffix as `KernelRSS.read`,
// so "which mihomo is mine" has one answer for both memory and liveness.
enum KernelProcessProbe {
    /// pid of the managed kernel, or nil when it is not running.
    ///
    /// `proc_pidpath` on another uid's process needs no entitlement on macOS for
    /// the path (unlike `proc_pidinfo`'s resident size), so this works against
    /// the root kernel too.
    nonisolated static func pid(pathSuffix: String = KernelRSS.kernelPathSuffix) -> Int32? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        let stride = MemoryLayout<kinfo_proc>.stride
        guard stride > 0 else { return nil }
        // +16 absorbs processes spawned between the two sysctl calls, so a
        // growth race does not need a second round trip.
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
            // Cheap prefilter before the path syscall: most rows are not mihomo.
            guard comm.contains("mihomo") else { continue }
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let n = proc_pidpath(pid, &path, UInt32(path.count))
            guard n > 0 else { continue }
            if String(cString: path).hasSuffix(pathSuffix) { return pid }
        }
        return nil
    }
}
