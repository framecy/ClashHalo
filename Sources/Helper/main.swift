import Foundation
import Security
import Darwin

let kHelperVersion = kSharedHelperVersion

private let kClientRequirement: String = {
    let team = ProcessInfo.processInfo.environment[kClashHaloTeamIDEnvKey]
    return helperClientRequirement(teamID: team)
}()
private let kClientRequirementHardened = helperRequirementIsHardened(kClientRequirement)

/// Validate that an incoming XPC peer is the ClashHalo app.
///
/// 路径锚定与 identifier 检查是 AND 关系，对所有客户端生效，没有任何一层可以单独放行：
/// 本机任意进程都能用 `codesign -s - -i com.clashhalo.app` 伪造 identifier，
/// 只靠 identifier 放行等于把 root 交给它。
func isAuthorizedClient(_ conn: NSXPCConnection) -> Bool {
    let pid = conn.processIdentifier
    guard pid > 0 else { return false }

    var code: SecCode?
    let attrs = [kSecGuestAttributePid: pid] as CFDictionary
    let haveCode = SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess && code != nil

    // 拿不到 code 对象或 bundle 路径时退回 proc_pidpath 的可执行路径：ad-hoc 构建下
    // Security framework 可能给不出路径，但可执行路径仍须落在允许的安装根。
    var pathOK = false
    var clientPath = ""
    if haveCode, let code {
        var staticCode: SecStaticCode?
        if SecCodeCopyStaticCode(code, SecCSFlags(rawValue: 0), &staticCode) == errSecSuccess,
           let sc = staticCode {
            var pathURL: CFURL?
            if SecCodeCopyPath(sc, SecCSFlags(rawValue: 0), &pathURL) == errSecSuccess,
               let path = (pathURL as URL?)?.path, isClashAppBundlePath(path) {
                pathOK = true
                clientPath = path
            }
        }
    }
    if !pathOK {
        var pathBuf = [Int8](repeating: 0, count: 4096)
        if proc_pidpath(pid, &pathBuf, 4096) > 0 {
            let path = String(cString: pathBuf)
            if isClashExecutablePath(path) {
                pathOK = true
                clientPath = path
            }
        }
    }
    guard pathOK else {
        log("isAuthorizedClient: REJECTED pid \(pid) — 路径未锚定到允许的安装根")
        return false
    }

    // flags 必须为空。`kSecCSDoNotValidateExecutable` / `kSecCSDoNotValidateResources`
    // 只适用于磁盘上的 SecStaticCode，传给运行中的 SecCode 恒返回 -67070
    // errSecCSInvalidFlags（与 requirement 是否匹配无关），会把合法客户端全部拒绝。
    // 完整校验还会核对运行中代码与磁盘签名一致；ad-hoc 签名同样能通过。
    var identifierOK = false
    var identifierStatus = errSecSuccess
    if haveCode, let code {
        var req: SecRequirement?
        if SecRequirementCreateWithString(kClientRequirement as CFString, [], &req) == errSecSuccess,
           let req {
            identifierStatus = SecCodeCheckValidity(code, [], req)
            identifierOK = identifierStatus == errSecSuccess
        } else {
            identifierStatus = errSecCSReqFailed
        }
    }
    guard identifierOK else {
        // 必须带上 OSStatus，否则 -67070 这类 flag 错误与 requirement 不匹配无法区分。
        log("isAuthorizedClient: REJECTED pid \(pid) — identifier 检查未通过 (status=\(identifierStatus), path=\(clientPath))")
        return false
    }

    log("isAuthorizedClient: accepted pid \(pid): \(clientPath) hardened=\(kClientRequirementHardened)")
    return true
}

/// 归一化客户端路径：先折叠 `..`/`~`，再解开软链，两步之后都不允许残留 `..`。
/// 这样 `/Applications/../tmp/evil/ClashHalo.app` 和指向伪造 bundle 的软链
/// 都会在比对之前现出真实位置。
private func canonicalClientPath(_ path: String) -> String? {
    let std = (path as NSString).standardizingPath
    guard !std.contains("..") else { return nil }
    let resolved = (std as NSString).resolvingSymlinksInPath
    guard !resolved.contains("..") else { return nil }
    return resolved
}

/// 允许的 bundle 父目录（入参已小写）。Release 只认 `/Applications`，Xcode 产物根仅 DEBUG 放行。
/// 不要加回 `~/Applications` 或 `/Volumes`：普通用户免管理员就能创建该目录或挂载任意镜像，
/// 放入同 identifier 的 ad-hoc 签名 App，成为伪客户端跳板。
/// DMG 首次运行脚本会先把 App 拷到 `/Applications` 再安装 Helper。
private func isAllowedBundleParent(_ lowercasedParent: String) -> Bool {
    let p = lowercasedParent
    if p == "/applications" { return true }
    let comps = p.split(separator: "/", omittingEmptySubsequences: true)
    #if DEBUG
    // `/x/Build/Products/Debug` 这类浅路径也能通过；DEBUG 只跑开发机，接受这个边界。
    if comps.count >= 5,
       p.hasSuffix("/build/products/debug") || p.hasSuffix("/build/products/release") { return true }
    #endif
    return false
}

/// True only for a genuine ClashHalo app bundle root path sitting at an allowed
/// install root，不是「路径里含有该子串」，也不是任意目录下的同名 bundle。
private func isClashAppBundlePath(_ path: String) -> Bool {
    guard let p = canonicalClientPath(path) else { return false }
    let comps = p.lowercased().split(separator: "/", omittingEmptySubsequences: true)
    guard comps.count >= 2, let last = comps.last,
          last == "clashhalo.app" || last == "clashpow.app" else { return false }
    return isAllowedBundleParent("/" + comps.dropLast().joined(separator: "/"))
}

/// True only for an executable inside ClashHalo.app/Contents/MacOS/ at an
/// allowed install root. 这四段必须正好落在路径末尾；裸 `contains` 会放行
/// `/tmp/evil/ClashHalo.app/Contents/MacOS/x`。
private func isClashExecutablePath(_ path: String) -> Bool {
    guard let p = canonicalClientPath(path) else { return false }
    let comps = p.lowercased().split(separator: "/", omittingEmptySubsequences: true)
    guard comps.count >= 5 else { return false }
    let n = comps.count
    guard comps[n - 2] == "macos", comps[n - 3] == "contents",
          comps[n - 4] == "clashhalo.app" || comps[n - 4] == "clashpow.app",
          !comps[n - 1].isEmpty else { return false }
    return isAllowedBundleParent("/" + comps[0..<(n - 4)].joined(separator: "/"))
}

/// The console user (uid + home), derived from /dev/console ownership and the
/// passwd database — never from an XPC client's path. nil when nobody is logged
/// in (root-owned console at boot).
private func consoleUser() -> (uid: uid_t, home: String)? {
    var st = stat()
    guard stat("/dev/console", &st) == 0, st.st_uid != 0,
          let pw = getpwuid(st.st_uid) else { return nil }
    let home = String(cString: pw.pointee.pw_dir)
    guard home.hasPrefix("/") else { return nil }
    return (st.st_uid, home)
}

func consoleRepairTarget() -> (uid: uid_t, dir: String)? {
    guard let u = consoleUser() else { return nil }
    return (u.uid, u.home + "/Library/Application Support/ClashHalo")
}

/// 行扫描 console user 的 config.yaml，回答「配置里 TUN 是否未开启」。
/// - `true`：tun.enable 非 true（未写该键时 mihomo 默认 false）；
/// - `false`：tun.enable 明确为 true；
/// - `nil`：配置读不到，此时不得清理 UP 接口，宁漏不误伤。
/// 口径与 EngineControl.scalar / YamlScalar 一致：只认无缩进的顶层 `tun:` 块，`#` 前须空白才算注释。
private func configSaysTunDisabled() -> Bool? {
    guard let target = consoleRepairTarget() else { return nil }
    guard let text = try? String(contentsOfFile: target.dir + "/config.yaml", encoding: .utf8) else { return nil }
    var inTunBlock = false
    var enableTrue: Bool? = nil  // nil = tun 块内未写 enable（mihomo 默认 false）
    for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
        let line = String(raw)
        let isIndented = line.hasPrefix(" ") || line.hasPrefix("\t")
        if !isIndented {
            if line.hasPrefix("tun:") { inTunBlock = true; continue }
            if line.contains(":") { inTunBlock = false }
            continue
        }
        guard inTunBlock, line.trimmingCharacters(in: .whitespaces).hasPrefix("enable:") else { continue }
        var v = line.trimmingCharacters(in: .whitespaces).dropFirst("enable:".count).trimmingCharacters(in: .whitespaces)
        // `#` 前须空白才是注释。
        if let hash = v.range(of: " #") { v = String(v[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces) }
        let bare = v.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        if bare.lowercased() == "true" { enableTrue = true }
        else if bare.lowercased() == "false" { enableTrue = false }
    }
    return enableTrue != true
}

/// Only permit launching a binary at the canonical ClashHalo kernel path.
/// - 先解开软链再比对，否则中间目录软链（…/bin → /tmp/evil）可把 root 执行指向任意二进制；
/// - 与 console user 的 home 精确全等，不后缀匹配任意用户的 home
///   （快速切换用户时，非控制台会话的内核启动会被拒）；
/// - ClashPow 旧数据目录保留用于迁移；
/// - 内核二进制本身不得是符号链接，即使指向合法位置。
func isAllowedKernelPath(_ path: String) -> Bool {
    let std = (path as NSString).standardizingPath
    guard !std.contains("..") else { return false }
    let fm = FileManager.default
    // 末段软链检查必须在解引用之前做（attributesOfItem 是 lstat 语义）。
    if let type = (try? fm.attributesOfItem(atPath: std))?[.type] as? FileAttributeType,
       type == .typeSymbolicLink { return false }
    let resolved = (std as NSString).resolvingSymlinksInPath
    guard !resolved.contains("..") else { return false }
    if KernelTrust.isPathInsideRootRepo(resolved) {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolved, isDirectory: &isDir), !isDir.boolValue else { return false }
        return true
    }
    guard let home = consoleUser()?.home else { return false }
    let canonicalHome = (home as NSString).resolvingSymlinksInPath
    guard resolved == canonicalHome + "/Library/Application Support/ClashHalo/bin/mihomo"
        || resolved == canonicalHome + "/Library/Application Support/ClashPow/bin/mihomo" else { return false }
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: resolved, isDirectory: &isDir), !isDir.boolValue else { return false }
    return true
}

/// Stage a hash-approved kernel into a root-owned repository and return the
/// root-owned path that may be executed. A user-writable source is never
/// executed directly: it is verified, copied, chowned and verified again.
private func stageVerifiedKernel(sourcePath: String) -> String? {
    guard let hash = KernelTrust.sha256(ofFileAt: sourcePath) else {
        log("startMihomo REJECTED: cannot hash kernel at \(sourcePath)")
        return nil
    }
    let official = KernelTrust.readEntries(at: KernelTrust.officialManifestPath)
    let custom = KernelTrust.readEntries(at: KernelTrust.customTrustPath)
    guard KernelTrust.isTrusted(hash: hash, in: official)
            || KernelTrust.isTrusted(hash: hash, in: custom) else {
        log("startMihomo REJECTED: kernel SHA-256 \(hash) is not in the official manifest or custom trust store")
        return nil
    }

    if KernelTrust.isPathInsideRootRepo(sourcePath) {
        let check = KernelTrust.verifyRootOwnedExecutable(path: sourcePath, expectedSHA256: hash)
        guard check.ok else {
            log("startMihomo REJECTED: root kernel repository entry failed verification: \(check.reason)")
            return nil
        }
        return sourcePath
    }

    guard let destination = KernelTrust.rootRepoPath(for: hash) else { return nil }
    let existing = KernelTrust.verifyRootOwnedExecutable(path: destination, expectedSHA256: hash)
    if existing.ok { return destination }

    let fm = FileManager.default
    let directory = (destination as NSString).deletingLastPathComponent
    do {
        try fm.createDirectory(atPath: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o755])
    } catch {
        log("startMihomo REJECTED: cannot create root kernel directory: \(error)")
        return nil
    }
    _ = chown(directory, 0, 0)
    _ = chmod(directory, 0o755)

    let temp = destination + ".new.\(UUID().uuidString)"
    do {
        try? fm.removeItem(atPath: temp)
        try fm.copyItem(atPath: sourcePath, toPath: temp)
        guard chown(temp, 0, 0) == 0, chmod(temp, 0o755) == 0 else {
            try? fm.removeItem(atPath: temp)
            log("startMihomo REJECTED: cannot set root ownership on staged kernel")
            return nil
        }
        let xattr = Process()
        xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattr.arguments = ["-cr", temp]
        xattr.standardOutput = Pipe(); xattr.standardError = Pipe()
        try? xattr.run(); xattr.waitUntilExit()
        if fm.fileExists(atPath: destination) { try fm.removeItem(atPath: destination) }
        try fm.moveItem(atPath: temp, toPath: destination)
    } catch {
        try? fm.removeItem(atPath: temp)
        log("startMihomo REJECTED: failed to stage verified kernel: \(error)")
        return nil
    }
    let finalCheck = KernelTrust.verifyRootOwnedExecutable(path: destination, expectedSHA256: hash)
    guard finalCheck.ok else {
        try? fm.removeItem(atPath: destination)
        log("startMihomo REJECTED: staged root kernel failed verification: \(finalCheck.reason)")
        return nil
    }
    log("startMihomo: staged verified kernel \(hash) at \(destination)")
    return destination
}

/// PIDs of root-owned mihomo processes launched from our root kernel repository.
/// Matching on the executable path (not the process name) is what keeps a
/// co-resident mihomo from another app out of our stop path.
private func ownedRootKernelPIDs() -> [Int32] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/ps")
    p.arguments = ["-axww", "-o", "pid=,uid=,comm="]
    let out = Pipe()
    p.standardOutput = out; p.standardError = Pipe()
    guard (try? p.run()) != nil else { return [] }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let text = String(data: data, encoding: .utf8) ?? ""
    let prefix = KernelTrust.rootRepoDirectory + "/"
    var pids: [Int32] = []
    for row in text.split(separator: "\n") {
        var rest = row.drop { $0 == " " }
        guard let pidEnd = rest.firstIndex(of: " "), let pid = Int32(rest[..<pidEnd]) else { continue }
        rest = rest[pidEnd...].drop { $0 == " " }
        guard let uidEnd = rest.firstIndex(of: " "), let uid = UInt32(rest[..<uidEnd]) else { continue }
        let comm = String(rest[uidEnd...].drop { $0 == " " })
        guard uid == 0, comm.hasPrefix(prefix) else { continue }
        pids.append(pid)
    }
    return pids
}

private func terminateOwnedRootKernelsLocked() {
    for pid in ownedRootKernelPIDs() {
        kill(pid, SIGTERM)
    }
    let deadline = Date().addingTimeInterval(0.4)
    while !ownedRootKernelPIDs().isEmpty && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.05)
    }
    for pid in ownedRootKernelPIDs() {
        kill(pid, SIGKILL)
    }
}

/// 尺寸闸是读-改-写，log() 会被多条 XPC 线程并发调用；
/// 无锁时两个线程可能同时判超、同时截断，把尾部写重。
private let logFileLock = NSLock()

func log(_ msg: String) {
    let logDir = "/Library/Logs/ClashHalo"
    let logFile = "\(logDir)/helper.log"
    let line = "[\(Date())] \(msg)\n"
    guard let data = line.data(using: .utf8) else { return }
    let fm = FileManager.default
    try? fm.createDirectory(atPath: logDir, withIntermediateDirectories: true)
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: logDir)
    if !fm.fileExists(atPath: logFile) { fm.createFile(atPath: logFile, contents: nil) }
    logFileLock.lock()
    defer { logFileLock.unlock() }
    if let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: logFile)) {
        defer { try? handle.close() }
        // 超过 5MB 时保留尾部约 1MB 而不是清零，事故后仍能回看最近现场。
        if let size = try? handle.seekToEnd(), size > 5 * 1024 * 1024 {
            let keep = 1 * 1024 * 1024
            try? handle.seek(toOffset: size - UInt64(keep))
            let tail = try? handle.read(upToCount: keep)
            try? handle.truncate(atOffset: 0)
            try? handle.seek(toOffset: 0)
            if let tail { handle.write(tail) }
        }
        _ = try? handle.seekToEnd()
        handle.write(data)
    }
}

/// 内核日志的最后若干行（单行拼接，便于随一行 helper.log 一起落盘）。
func tailOfKernelLog(_ path: String, lines: Int) -> String {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return "" }
    return text.split(separator: "\n")
        .suffix(lines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .joined(separator: " | ")
}

private func runSysctl(_ key: String, _ value: String) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/sysctl")
    p.arguments = ["-w", "\(key)=\(value)"]
    let err = Pipe()
    p.standardError = err
    p.standardOutput = Pipe()
    do {
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let data = err.fileHandleForReading.readDataToEndOfFile()
            let msg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            log("sysctl \(key)=\(value) failed status \(p.terminationStatus) \(msg)")
            return false
        }
        return true
    } catch {
        log("sysctl \(key)=\(value) failed: \(error)")
        return false
    }
}

class Helper: NSObject, HelperProtocol {
    /// Shared across all XPC connection instances — NSXPCListener creates a new
    /// Helper() per connection, so an instance var would always be nil on stop.
    private static var mihomoProcess: Process?
    /// Guards concurrent access to mihomoProcess from parallel XPC connections.
    private static let processLock = NSLock()

    /// Which system-level mutations this helper performed for the current
    /// client session. Client-death cleanup is gated on these so a session
    /// that never enabled anything cannot clobber user DNS / proxy / kernels.
    fileprivate static var stateMihomoStarted = false
    fileprivate static var stateProxyOn = false
    fileprivate static var stateGatewayOn = false
    /// Mixed-port of the last proxy this helper wrote (0 = forgotten, e.g.
    /// after a helper restart). Client-death cleanup uses it to scope the
    /// check to our own proxy, so a co-resident proxy app's settings survive.
    fileprivate static var stateLastProxyPort = 0
    fileprivate static let stateLock = NSLock()

    fileprivate static func setState(_ apply: (inout Bool, inout Bool, inout Bool) -> Void) {
        stateLock.lock(); defer { stateLock.unlock() }
        apply(&stateMihomoStarted, &stateProxyOn, &stateGatewayOn)
    }

    /// Arm the client-death watchdog for the connection currently being served.
    /// Every state-mutating XPC method must call this: the PID that turned
    /// something on is the one whose death must trigger cleanup.
    fileprivate static func armWatchForCurrentClient() {
        if let pid = NSXPCConnection.current()?.processIdentifier, pid > 0 {
            HelperDelegate.armClientWatch(pid: pid)
        }
    }

    func getVersion(withReply reply: @escaping (String) -> Void) {
        log("getVersion called")
        reply(kHelperVersion)
    }

    func registerKernelHash(_ sha256: String, version: String, source: String, custom: Bool,
                            withReply reply: @escaping (Bool) -> Void) {
        guard let hash = KernelTrust.normalizeSHA256(sha256),
              version.count <= 128, source.count <= 512 else {
            log("registerKernelHash REJECTED: invalid hash/version/source")
            reply(false); return
        }
        let path = custom ? KernelTrust.customTrustPath : KernelTrust.officialManifestPath
        var entries = KernelTrust.readEntries(at: path)
        let stamp = ISO8601DateFormatter().string(from: Date())
        entries.append(.init(sha256: hash, version: version, source: source, trustedAt: stamp))
        let ok = KernelTrust.writeEntries(entries, to: path)
        log("registerKernelHash: \(ok ? "stored" : "FAILED") \(custom ? "custom" : "official") \(hash) (\(version)) from \(source)")
        if ok { Self.armWatchForCurrentClient() }
        reply(ok)
    }

    func setSystemProxy(enabled: Bool, port: Int, withReply reply: @escaping (Bool) -> Void) {
        log("setSystemProxy(enabled: \(enabled), port: \(port))")
        let ok = ProxyManager.setSystemProxy(enabled: enabled, port: port)
        // Track intent even on partial failure: some services may have been
        // configured before an error, so a later cleanup disable is the safe state.
        Self.setState { _, proxyOn, _ in proxyOn = enabled }
        Self.stateLock.lock()
        Self.stateLastProxyPort = port
        Self.stateLock.unlock()
        if enabled { Self.armWatchForCurrentClient() }
        reply(ok)
    }

    func startMihomo(binPath: String, homeDir: String, withReply reply: @escaping (Bool) -> Void) {
        log("startMihomo(binPath: \(binPath), homeDir: \(homeDir))")
        guard isAllowedKernelPath(binPath) else {
            log("startMihomo REJECTED: binPath not in allowlist: \(binPath)")
            reply(false); return
        }
        guard let target = consoleRepairTarget(),
              (homeDir as NSString).standardizingPath == target.dir,
              !homeDir.contains("..") else {
            log("startMihomo REJECTED: homeDir is not the console user's ClashHalo data directory")
            reply(false); return
        }
        guard let executablePath = stageVerifiedKernel(sourcePath: binPath) else {
            reply(false); return
        }

        Self.processLock.lock()
        defer { Self.processLock.unlock() }

        // Poll instead of a fixed sleep: in the common restart case the process has
        // already exited and must not pay a latency penalty.
        if let existing = Self.mihomoProcess, existing.isRunning {
            existing.terminate()
            let deadline = Date().addingTimeInterval(0.5)
            while existing.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if existing.isRunning { kill(existing.processIdentifier, SIGKILL) }
        }
        Self.mihomoProcess = nil

        terminateOwnedRootKernelsLocked()

        // A root session leaves cache.db, providers/, ruleset/ and ui/ owned by root;
        // the next user-mode kernel then fails on permission denied and silently loses
        // store-selected and GEO updates. Return the tree to the console user before
        // every root spawn. This is a root chown, so use only `target` (rebuilt from the
        // passwd database), never the caller's path. Owner only, never group. The stat
        // skips the recursive walk when the owner is correct, to stay within the GUI's 8s XPC timeout.
        var dst = stat()
        if stat(target.dir, &dst) == 0, dst.st_uid != target.uid {
            let fix = Process()
            fix.executableURL = URL(fileURLWithPath: "/usr/sbin/chown")
            fix.arguments = ["-R", String(target.uid), target.dir]
            let errPipe = Pipe()
            fix.standardOutput = Pipe(); fix.standardError = errPipe
            try? fix.run(); fix.waitUntilExit()
            if fix.terminationStatus != 0 {
                let tail = String(data: errPipe.fileHandleForReading
                    .readDataToEndOfFile().prefix(512), encoding: .utf8) ?? ""
                log("startMihomo: chown \(target.uid) \(target.dir) status \(fix.terminationStatus) \(tail)")
            } else {
                log("startMihomo: repaired data-dir ownership to uid \(target.uid)")
            }
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = ["-d", homeDir]
        var env = ProcessInfo.processInfo.environment
        env["GOGC"] = "50"
        env["GODEBUG"] = "madvdontneed=1"
        process.environment = env

        let logDir = "/Library/Logs/ClashHalo"
        try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
        let logFile = "\(logDir)/mihomo-root.log"
        var rootLogHandle: FileHandle?
        FileManager.default.createFile(atPath: logFile, contents: nil)
        if let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: logFile)) {
            // Error spam such as `batch read packet` can write 63 GB in one hour. This cap
            // applies only at spawn; storms within a session are stopped by the app watchdog.
            let logBytes = ((try? FileManager.default.attributesOfItem(atPath: logFile))?[.size] as? Int64) ?? 0
            if logBytes > 50 * 1024 * 1024 {
                try? handle.truncate(atOffset: 0)
                log("startMihomo: mihomo-root.log over cap, truncated")
            }
            // `FileHandle(forWritingTo:)` 打开即 offset=0，不移到末尾会抹掉上一轮内核的退出原因。
            handle.seekToEndOfFile()
            process.standardOutput = handle
            process.standardError = handle
            rootLogHandle = handle
        }

        do {
            try process.run()
            Self.mihomoProcess = process
            Self.setState { mihomo, _, _ in mihomo = true }
            Self.armWatchForCurrentClient()
            // 两轮输出首尾相接时，这一行是唯一的归属证据。
            if let handle = rootLogHandle {
                let stamp = ISO8601DateFormatter().string(from: Date())
                try? handle.write(contentsOf: Data("=== ClashHalo spawn pid=\(process.processIdentifier) at \(stamp) mode=root ===\n".utf8))
            }
            // 没有这个回调，root 内核安静退出时 Helper 与 App 都不会有任何记录。
            process.terminationHandler = { proc in
                let status = proc.terminationStatus
                let signalled = proc.terminationReason == .uncaughtSignal
                let tail = tailOfKernelLog(logFile, lines: 20)
                log("内核进程已退出（root 模式）：pid \(proc.processIdentifier)，"
                    + (signalled ? "被信号终止（signal \(status)）" : "退出码 \(status)")
                    + (tail.isEmpty ? "；日志无内容" : "；最后 20 行：\(tail)"))
                Helper.setState { mihomo, _, _ in mihomo = false }
            }
            log("startMihomo: started pid \(process.processIdentifier) from \(executablePath)")
            reply(true)
        } catch {
            log("startMihomo: failed to start: \(error)")
            reply(false)
        }
    }

    static func stopMihomoInternal() {
        log("stopMihomoInternal called")
        setState { mihomo, _, _ in mihomo = false }
        processLock.lock()
        defer { processLock.unlock() }
        if let process = mihomoProcess, process.isRunning {
            process.terminate()
            // Keep this short: GUI callStopMihomo has a 4s hard timeout.
            let deadline = Date().addingTimeInterval(0.6)
            while process.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if process.isRunning {
                log("stopMihomoInternal: SIGTERM timeout, sending SIGKILL to pid \(process.processIdentifier)")
                kill(process.processIdentifier, SIGKILL)
            }
            mihomoProcess = nil
        }
        terminateOwnedRootKernelsLocked()
    }

    func stopMihomo(withReply reply: @escaping (Bool) -> Void) {
        log("stopMihomo called")
        DispatchQueue.global(qos: .userInitiated).async {
            Self.stopMihomoInternal()
            reply(true)
        }
    }

    func setGatewayMode(enabled: Bool, withReply reply: @escaping (Bool) -> Void) {
        let value = enabled ? "1" : "0"
        let keys = [
            "net.inet.ip.forwarding",
            "net.inet6.ip6.forwarding"
        ]
        var ok = true
        var written: [String] = []

        for key in keys {
            if runSysctl(key, value) {
                written.append(key)
            } else {
                ok = false
            }
        }

        // 开启半失败时回滚已写入项，避免留下 v4 开 / v6 关的半开转发。
        // 记账反映真实系统状态而非请求值：回滚或关闭不彻底时仍有转发开着，
        // 必须记 true，交客户端死亡清理兜底。
        var halfOpen = false
        if !ok {
            if enabled {
                var rollbackOK = true
                for key in written {
                    if !runSysctl(key, "0") { rollbackOK = false }
                }
                if rollbackOK {
                    log("setGatewayMode: 部分失败，已回滚 \(written.joined(separator: ", "))=0")
                } else {
                    halfOpen = true
                    log("setGatewayMode: 部分失败且回滚不彻底 — 半开状态，转发可能仍开启，交死亡清理兜底")
                }
            } else {
                halfOpen = true
                log("setGatewayMode: 关闭不彻底 — 半开状态，仍有转发未关，交死亡清理兜底")
            }
        }

        let effective = ok ? enabled : halfOpen
        log("setGatewayMode: \(enabled) -> \(ok ? "success" : "failed")（记账 gateway=\(effective)）")
        Self.setState { _, _, gateway in gateway = effective }
        if effective { Self.armWatchForCurrentClient() }
        reply(ok)
    }

    // MARK: - Exclude routes
    //
    // These prefixes belong to other tunnels (Tailscale, ZeroTier, a corporate VPN).
    // The caller reads them from the route table, so most were installed by their
    // owner and are still managed by it. A route we did not create is never ours to
    // delete: tailscaled only reprograms on a netmap change, so a deleted peer route
    // does not come back. Install only what is missing, record only what `route add`
    // created, and re-verify that a route still points where we put it before deleting.

    /// Routes this helper created itself, `dest -> iface`. Never populated from
    /// the caller's wish list.
    ///
    /// Persisted because the helper restarts on every app upgrade; losing the record
    /// leaves orphan routes that nothing can attribute or withdraw.
    private static var addedRoutes: [String: String] = {
        (NSDictionary(contentsOfFile: addedRoutesPath) as? [String: String]) ?? [:]
    }()

    private static let addedRoutesPath = "/Library/Application Support/ClashHalo/added-routes.plist"

    /// Best-effort: a failed write only risks orphan routes after a helper restart.
    private static func persistAddedRoutes() {
        let dir = (addedRoutesPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        (addedRoutes as NSDictionary).write(toFile: addedRoutesPath, atomically: true)
    }

    fileprivate static let routesLock = NSLock()

    /// The interface carrying exactly `dest`, nil when nothing routes that prefix.
    private static func routeInterface(exactly dest: String) -> String? {
        RouteTable.interface(exactly: dest)
    }

    private static func runRoute(_ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/route")
        p.arguments = args
        p.standardOutput = Pipe(); p.standardError = Pipe()
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0
        } catch {
            log("route \(args.joined(separator: " ")): exec failed: \(error)")
            return false
        }
    }

    private static func routeArgs(_ verb: String, dest: String, iface: String) -> [String] {
        let isHost = !dest.contains("/") || dest.hasSuffix("/32")
        let destClean = dest.replacingOccurrences(of: "/32", with: "")
        return isHost
            ? ["-n", verb, "-host", destClean, "-interface", iface]
            : ["-n", verb, "-net", dest, "-interface", iface]
    }

    /// Withdraw every route this helper installed. Each one is re-verified
    /// first: if it no longer points where we put it, its owner has taken it
    /// over and deleting would destroy their route, not ours.
    fileprivate static func cleanupAllExcludeRoutesInternal() {
        // A prefix that must never point at a tunnel is wrong whether or not we
        // still hold the record that put it there.
        _ = reclaimOrphanedPeerRoutes()
        let ours = addedRoutes
        addedRoutes.removeAll()
        persistAddedRoutes()
        for (dest, iface) in ours {
            guard routeInterface(exactly: dest) == iface else {
                log("cleanupAllExcludeRoutes: \(dest) 已不指向 \(iface)，跳过删除（归属已变）")
                continue
            }
            if !runRoute(routeArgs("delete", dest: dest, iface: iface)) {
                log("cleanupAllExcludeRoutes: route delete \(dest) -> \(iface) 失败")
            }
        }
    }

    /// Delete interface routes into a tunnel for prefixes that may never live
    /// there: link-only ranges and this machine's own attached subnets. Runs against
    /// the route table itself, so it also catches entries whose record was lost.
    /// Two conditions protect a peer's own routes: the route must be unscoped (a peer's
    /// routes for these prefixes are interface-scoped and legitimate), and its Gateway
    /// column must repeat the interface name, which only `route add -interface` produces.
    private static func reclaimOrphanedPeerRoutes(in table: [RouteTable.Entry]? = nil) -> Int {
        let owners = PeerRouteGuard.localSubnetOwners()
        let localSubnets = Array(owners.keys)
        var removed = 0
        for entry in (table ?? RouteTable.current())
        where entry.interface.hasPrefix("utun")
            && entry.interface != kPinnedTunDevice
            && !entry.isScoped
            && entry.isInterfaceRoute
            && PeerRouteGuard.isForbidden(entry.cidr, localSubnets: localSubnets) {
            guard runRoute(routeArgs("delete", dest: entry.cidr, iface: entry.interface)) else {
                log("reclaimOrphanedPeerRoutes: 撤回 \(entry.cidr) -> \(entry.interface) 失败")
                continue
            }
            log("reclaimOrphanedPeerRoutes: 已撤回 \(entry.cidr) -> \(entry.interface)（该前缀不得指向隧道）")
            addedRoutes.removeValue(forKey: entry.cidr)
            removed += 1

            // The tunnel route replaced the NIC's own subnet route, so withdrawing it
            // can leave the LAN with no route at all. Put the prefix back on the
            // interface attached to it, but only if nothing else picked it up meanwhile.
            if let owner = owners[entry.cidr], RouteTable.interface(exactly: entry.cidr) == nil {
                if runRoute(routeArgs("add", dest: entry.cidr, iface: owner)) {
                    log("reclaimOrphanedPeerRoutes: 已将 \(entry.cidr) 归还直连网卡 \(owner)")
                } else {
                    log("reclaimOrphanedPeerRoutes: 归还 \(entry.cidr) -> \(owner) 失败，请检查网络")
                }
            }
        }
        return removed
    }

    /// 向路由表注入/维持排除路由（TUN 共存时把对端网段指回原虚拟接口）。
    ///
    /// 返回 `false` 只代表属于本应用的写操作失败。拒绝是正确防护而不是失败：
    /// 链路专用前缀与本机直连网段指向隧道等于凭空制造劫持。
    /// 拒绝只计入 refused 与日志，不影响返回值，供 GUI 归属追踪对账。
    func setupExcludeRoutes(_ routes: [String: String], withReply reply: @escaping (Bool) -> Void) {
        Self.routesLock.lock()
        defer { Self.routesLock.unlock() }

        var installed = 0, present = 0, failed = 0, refused = 0
        var refusedList = [String]()
        var stillOurs = [String: String]()

        // Repair first, including orphans from a previous process.
        let table = RouteTable.current()
        let reclaimed = Self.reclaimOrphanedPeerRoutes(in: table)

        // The caller applies the same rule (see `Coexistence.routesByInterface`);
        // enforce it again so an older GUI cannot reintroduce the LAN hijack.
        let localSubnets = PeerRouteGuard.localAttachedSubnets()
        var validatedRoutes: [String: String] = [:]
        for (dest, iface) in routes {
            guard RouteInputValidator.isValidIPv4CIDR(dest) else {
                log("setupExcludeRoutes: 拒绝 \(dest) — 非法 IPv4 CIDR")
                refused += 1; refusedList.append(dest); continue
            }
            guard RouteInputValidator.isValidInterfaceName(iface), if_nametoindex(iface) != 0 else {
                log("setupExcludeRoutes: 拒绝 \(dest) -> \(iface) — 非法或不存在接口")
                refused += 1; refusedList.append(dest); continue
            }
            guard !PeerRouteGuard.isForbidden(dest, localSubnets: localSubnets) else {
                log("setupExcludeRoutes: 拒绝 \(dest) — 链路专用或本机直连网段，不得指向隧道")
                refused += 1; refusedList.append(dest); continue
            }
            validatedRoutes[dest] = iface
        }
        let acceptedRoutes = validatedRoutes

        // Withdraw only entries we created that are no longer wanted.
        for (dest, iface) in Self.addedRoutes where acceptedRoutes[dest] != iface {
            if Self.routeInterface(exactly: dest) == iface {
                if Self.runRoute(Self.routeArgs("delete", dest: dest, iface: iface)) {
                    continue
                }
                // 撤回失败必须保留记账，否则这条路由从此无主、再也撤不回。
                log("setupExcludeRoutes: 撤回 \(dest) -> \(iface) 失败，保留记账交下轮")
                stillOurs[dest] = iface
                failed += 1
            }
        }

        for (dest, iface) in acceptedRoutes {
            if let current = RouteTable.interface(exactly: dest, in: table) {
                if current == iface {
                    // The peer installed it and still owns it. Do not record it,
                    // or teardown would delete theirs.
                    present += 1
                    // Carry a prior self-install forward so we can still withdraw it.
                    if Self.addedRoutes[dest] == iface { stillOurs[dest] = iface }
                    continue
                }
                if current != kPinnedTunDevice {
                    // Someone else's route is not ours to override.
                    log("setupExcludeRoutes: \(dest) 由 \(current) 承载（期望 \(iface)），非本应用所有，保持不动")
                    present += 1
                    continue
                }
                // Our own TUN's auto-route took the peer's prefix. This one is ours
                // to correct; record it so teardown does not leave our override behind.
                log("setupExcludeRoutes: \(dest) 被本应用 TUN(\(current)) 抢占，改回 \(iface)")
                _ = Self.runRoute(Self.routeArgs("delete", dest: dest, iface: current))
                if Self.runRoute(Self.routeArgs("add", dest: dest, iface: iface)) {
                    stillOurs[dest] = iface
                    installed += 1
                } else {
                    log("setupExcludeRoutes: 夺回 \(dest) -> \(iface) 失败")
                    failed += 1
                }
                continue
            }
            if Self.runRoute(Self.routeArgs("add", dest: dest, iface: iface)) {
                stillOurs[dest] = iface
                installed += 1
            } else {
                log("setupExcludeRoutes: route add \(dest) -> \(iface) 失败")
                failed += 1
            }
        }

        Self.addedRoutes = stillOurs
        Self.persistAddedRoutes()
        log("setupExcludeRoutes: 请求 \(acceptedRoutes.count) 条 — 新建 \(installed)、已存在保持不动 \(present)、失败 \(failed)、拒绝 \(refused)、回收孤儿 \(reclaimed)；自有记账 \(stillOurs.count) 条")
        if !refusedList.isEmpty {
            log("setupExcludeRoutes: 被拒网段（防护性拒绝，不计失败）：\(refusedList.joined(separator: ", "))")
        }
        Self.armWatchForCurrentClient()
        reply(failed == 0)
    }

    func cleanupAllExcludeRoutes(withReply reply: @escaping (Bool) -> Void) {
        log("cleanupAllExcludeRoutes called")
        Self.routesLock.lock()
        Self.cleanupAllExcludeRoutesInternal()
        Self.routesLock.unlock()
        reply(true)
    }

    func cleanupTUNResidual(withReply reply: @escaping (Bool) -> Void) {
        log("cleanupTUNResidual called")
        // UP 接口只有「配置关 + 固定设备名」双证据才允许清理。这里取「配置关」证据，
        // UP / 设备名由 ProxyManager 判定。Helper 写点必须自证，不能依赖 GUI 的门。
        // DOWN 的 198.18 utun 只可能是残留，不受此限制。
        let tunDisabled = configSaysTunDisabled()
        switch tunDisabled {
        case .some(true):
            break
        case .some(false):
            log("cleanupTUNResidual: config.yaml tun.enable=true，UP 接口清理被自证拦下（宁漏不误伤）")
        case .none:
            log("cleanupTUNResidual: config.yaml 读不到/无法判定，UP 接口清理被自证拦下（宁漏不误伤）")
        }
        // Share the lock with setupExcludeRoutes / cleanupAllExcludeRoutes so we
        // never delete routes while another call is injecting them.
        Self.routesLock.lock()
        let ok = ProxyManager.cleanupTUNResidual(configTunDisabled: tunDisabled)
        Self.routesLock.unlock()
        reply(ok)
    }
}

class HelperDelegate: NSObject, NSXPCListenerDelegate {
    /// Active connections per client PID. Cleanup only fires when a client's last
    /// connection closes and the process is confirmed gone; otherwise short-lived
    /// one-shot connections would trigger cleanup while the app is still running.
    private static var activeConnections: [Int32: Int] = [:]
    private static let connLock = NSLock()

    // MARK: Client process watchdog (v1.0.20)
    //
    // The GUI mostly uses throwaway connections that live ~50ms per call, so a
    // force-quit usually happens with no connection open and the invalidation path
    // below never fires, leaking root mihomo, system proxy and tunnel DNS.
    // A NOTE_EXIT source on the client PID fires on any death, force quit included.
    private static var clientWatch: DispatchSourceProcess?
    private static var watchedPid: Int32 = 0
    /// Most recent accepted connection (any pid). A fresh live client after the
    /// watched pid died means a relaunched app now owns the kernel/proxy state,
    /// so death cleanup must stand down.
    private static var lastSeenClient: (pid: Int32, at: Date) = (0, .distantPast)

    static func armClientWatch(pid: Int32) {
        connLock.lock(); defer { connLock.unlock() }
        if watchedPid == pid, clientWatch != nil { return }
        clientWatch?.cancel()
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit,
                                                   queue: DispatchQueue.global())
        src.setEventHandler {
            log("clientWatch: watched pid \(pid) exited")
            // Give an immediate relaunch (app update / crash-restart) time to
            // reconnect and take over. Ownership and once-only checks live inside
            // handleClientExit so both entry points are guarded identically.
            DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) {
                HelperDelegate.handleClientExit(pid: pid)
            }
        }
        src.setCancelHandler { }
        src.resume()
        watchedPid = pid
        clientWatch = src
        log("armClientWatch: watching pid \(pid)")
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        log("New connection attempt from pid: \(newConnection.processIdentifier)")
        guard isAuthorizedClient(newConnection) else {
            log("REJECTED unauthorized connection from pid \(newConnection.processIdentifier)")
            return false
        }
        newConnection.exportedInterface = NSXPCInterface(with: HelperProtocol.self)
        newConnection.exportedObject = Helper()

        let clientPid = newConnection.processIdentifier

        Self.connLock.lock()
        Self.activeConnections[clientPid, default: 0] += 1
        Self.lastSeenClient = (clientPid, Date())
        Self.connLock.unlock()

        // Arm for any authenticated client, not just after a state-mutating call.
        // If the helper restarts mid-session, the previous watch is gone and a later
        // force-quit would leak proxy, DNS and the root kernel. This is safe because
        // handleClientExit is a no-op when nothing needs undoing.
        Self.armClientWatch(pid: clientPid)

        newConnection.invalidationHandler = {
            log("Connection invalidated from pid \(clientPid)")

            Self.connLock.lock()
            let remaining = (Self.activeConnections[clientPid] ?? 1) - 1
            if remaining <= 0 {
                Self.activeConnections[clientPid] = nil
            } else {
                Self.activeConnections[clientPid] = remaining
            }
            Self.connLock.unlock()

            guard remaining <= 0 else {
                log("pid \(clientPid) still has \(remaining) active connection(s). Skipping cleanup check.")
                return
            }

            // The 2s grace covers the gap between one-shot connection teardown and an
            // immediately following new connection from the same client.
            DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) {
                Self.connLock.lock()
                let reopened = (Self.activeConnections[clientPid] ?? 0) > 0
                Self.connLock.unlock()
                guard !reopened else {
                    log("pid \(clientPid) reopened a connection during grace. Skipping cleanup.")
                    return
                }
                // The helper runs as root, so EPERM is not returned for an existing
                // process; any non-zero result means it is gone (ESRCH).
                if kill(clientPid, 0) != 0 {
                    log("Client process with pid \(clientPid) has exited. Performing cleanup.")
                    HelperDelegate.handleClientExit(pid: clientPid)
                } else {
                    log("Client process with pid \(clientPid) is still running. Skipping cleanup.")
                }
            }
        }

        newConnection.resume()
        return true
    }

    /// Pids whose cleanup already ran. Each of a client's connections invalidates
    /// separately, so without this the teardown would run once per connection.
    private static var cleanedPids: [Int32] = []

    /// True when a newer session already owns the system state: some connection
    /// is open, or a different client pid was seen recently and is still alive.
    ///
    /// Both cleanup paths must consult this. Otherwise a dead session's teardown can
    /// disable the system proxy that the live session has just enabled.
    private static func newerSessionOwnsState(deadPid: Int32) -> Bool {
        connLock.lock()
        let hasActive = !activeConnections.isEmpty
        let recent = lastSeenClient
        connLock.unlock()
        if hasActive {
            log("cleanup: active connection present — newer session owns state")
            return true
        }
        if recent.pid != deadPid, recent.pid > 0,
           Date().timeIntervalSince(recent.at) < 15, kill(recent.pid, 0) == 0 {
            log("cleanup: newer live client pid \(recent.pid) seen — skip")
            return true
        }
        return false
    }

    /// Only this helper can spawn a root-owned kernel from the root repository, so
    /// one that survives its dead client is by definition our orphan.
    private static func isRootMihomoRunning() -> Bool {
        !ownedRootKernelPIDs().isEmpty
    }

    fileprivate static func handleClientExit(pid: Int32) {
        // Every connection of a dying client invalidates independently, so this is
        // entered several times per exit.
        connLock.lock()
        let alreadyCleaned = cleanedPids.contains(pid)
        if !alreadyCleaned {
            cleanedPids.append(pid)
            if cleanedPids.count > 32 { cleanedPids.removeFirst(cleanedPids.count - 32) }
        }
        connLock.unlock()
        guard !alreadyCleaned else {
            log("handleClientExit for pid \(pid): already cleaned — skip")
            return
        }

        // Never tear down state a newer, live session owns.
        guard !newerSessionOwnsState(deadPid: pid) else {
            log("handleClientExit for pid \(pid): newer session active — skip")
            return
        }

        // Snapshot and clear atomically: cleanup runs at most once per session and only
        // reverts what this helper actually set.
        Helper.stateLock.lock()
        let hadMihomo = Helper.stateMihomoStarted
        let hadProxy = Helper.stateProxyOn
        let hadGateway = Helper.stateGatewayOn
        Helper.stateMihomoStarted = false
        Helper.stateProxyOn = false
        Helper.stateGatewayOn = false
        Helper.stateLock.unlock()

        connLock.lock()
        clientWatch?.cancel()
        clientWatch = nil
        watchedPid = 0
        connLock.unlock()

        // The session flags above are lost whenever the helper restarts, notably after
        // its own upgrade. Relying on them alone would leave a loopback system proxy
        // pointing at a dead kernel (total blackout) and an orphan root mihomo. So each
        // destructive step also checks an observable fact that only we (or a dead local
        // proxy) can have caused, never user-owned configuration.
        Helper.stateLock.lock()
        let rememberedPort = Helper.stateLastProxyPort
        Helper.stateLock.unlock()
        // A loopback proxy is ours to clear only when it points at the port we last
        // wrote; an unscoped match would wipe a co-resident proxy app's settings
        // (Surge / ClashX). Unscoped remains only as the fallback when the helper
        // restarted and forgot the port, where avoiding a blackout takes priority.
        let loopbackProxyLive = ProxyManager.anyServiceProxiesToLoopback(
            port: rememberedPort > 0 ? rememberedPort : nil)
        let orphanRootKernel = isRootMihomoRunning()
        let cleanProxy = hadProxy || loopbackProxyLive
        let cleanKernel = hadMihomo || orphanRootKernel

        guard cleanKernel || cleanProxy || hadGateway else {
            log("handleClientExit for pid \(pid): no helper-owned state — nothing to clean")
            return
        }

        // Check takeover again: the probes above fork subprocesses and take hundreds of
        // ms, a window in which a replacement app can connect. Without this, the steps
        // below kill the new client's freshly spawned root kernel.
        guard !newerSessionOwnsState(deadPid: pid) else {
            log("handleClientExit for pid \(pid): newer session appeared during cleanup — stand down")
            return
        }

        log("handleClientExit for pid \(pid): cleaning (mihomo=\(hadMihomo)/orphanRoot=\(orphanRootKernel) proxy=\(hadProxy)/loopbackLive=\(loopbackProxyLive) gateway=\(hadGateway))")

        if cleanKernel {
            Helper.stopMihomoInternal()
        }

        Helper.routesLock.lock()
        Helper.cleanupAllExcludeRoutesInternal()
        Helper.routesLock.unlock()

        // A loopback proxy with no kernel behind it is a blackout, so clear it
        // regardless of session memory.
        if cleanProxy {
            let proxyReset = ProxyManager.setSystemProxy(enabled: false, port: 7890)
            log("handleClientExit: system proxy disabled (\(proxyReset))")
        }

        // Both steps are no-ops when there is nothing to undo, so run them
        // unconditionally: a restarted helper cannot remember this state.
        // downedOnly spares healthy co-resident VPN tunnels (Shadowrocket etc.)
        // that share the 198.18.x range.
        Thread.sleep(forTimeInterval: 0.3)   // let the kernel reap the utun first
        Helper.routesLock.lock()
        _ = ProxyManager.cleanupTUNResidual(downedOnly: true)
        Helper.routesLock.unlock()
        let dnsReport = ProxyManager.restoreDNSIfTunnelPinned()
        log("handleClientExit: tunnel-pinned DNS 恢复结果：\(dnsReport.summary)")
        if !dnsReport.allClear {
            // 系统 DNS 可能仍钉在 198.18.x 上，这会断网。Helper 刻意不兜底写公网 DNS
            // （会践踏用户自己的自定义 DNS），交 GUI 下次启动的 sweep 续修。
            log("handleClientExit: DNS 未完全恢复 failed=\(dnsReport.failed) unreadable=\(dnsReport.unreadable)，需 GUI 侧 sweep 续修")
        }

        // v4 与 v6 都要关，否则 v6 转发会永久残留。
        if hadGateway {
            let v4 = runSysctl("net.inet.ip.forwarding", "0")
            let v6 = runSysctl("net.inet6.ip6.forwarding", "0")
            log("handleClientExit: IP forwarding disabled (v4=\(v4) v6=\(v6))")
        }
    }
}

log("Helper starting up (v\(kHelperVersion))...")
let delegate = HelperDelegate()
let listener = NSXPCListener(machServiceName: "com.clashhalo.helper")
listener.delegate = delegate
log("Listener resuming...")
listener.resume()
log("Helper entering main loop.")
RunLoop.main.run()
