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
/// 结构（XPC-1 修复，2026-11-15 审计）：路径锚定与 identifier 检查是 AND 关系，
/// 对**所有**客户端生效，没有任何一层可以单独放行——
///   1. 路径锚定（必经）：SecCodeCopyPath 取 bundle 根路径，拿不到时退回
///      proc_pidpath 的可执行路径；归一化（折叠 `..` + 解软链）后必须落在
///      允许的安装根内（见 canonicalClientPath / isAllowedBundleParent）。
///   2. identifier 检查（必经）：Security framework requirement 匹配
///      com.clashhalo.app，**完整校验**（不能带 DoNotValidate* 豁免 flag，见下）。
/// 旧结构是三层逐级放宽：Layer1 identifier 通过即 return true，路径锚定只在
/// Layer1 失败时才跑——本机任意进程 `codesign -s - -i com.clashhalo.app` 即可
/// 绕过全部路径校验提权到 root（审计 XPC-1 / 主审复核 verified-core F1）。
func isAuthorizedClient(_ conn: NSXPCConnection) -> Bool {
    let pid = conn.processIdentifier
    guard pid > 0 else { return false }

    var code: SecCode?
    let attrs = [kSecGuestAttributePid: pid] as CFDictionary
    let haveCode = SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess && code != nil

    // 第一步：路径锚定。SecCodeCopyPath 给的是 .app bundle 根；拿不到 code
    // 对象或 bundle 路径时退回 proc_pidpath 的可执行路径（ad-hoc 构建下
    // Security framework 可能给不出路径，但可执行路径仍须落在允许的安装根）。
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

    // 第二步：identifier 检查（完整校验，flags 为空）。
    //
    // 为什么不是「只校验签名元数据」：`kSecCSDoNotValidateExecutable` /
    // `kSecCSDoNotValidateResources`（= 旧实现的 kSecCSBasicValidateOnly）被传进
    // `SecCodeCheckValidity` 时，对象是**运行中的 SecCode**而不是磁盘上的
    // SecStaticCode。系统对这个组合直接判非法：实测 macOS 27.3 返回
    // -67070 errSecCSInvalidFlags（CSCommon.h:76「invalid or inappropriate API
    // flag(s) specified」），与 requirement 是否匹配毫无关系。
    //
    // 事故（2026-11-16，Helper 1.0.31）：1.0.30 及以前 identifier 检查同样恒失败，
    // 但失败后会掉到 Layer2/3 的路径 fallback 放行，所以「看不出问题」；1.0.31 把
    // 鉴权改成路径 + identifier 双必经之后，这一关成了死门——合法客户端被永久
    // 拒绝，TUN / 系统代理 / 网关全线失效，日志里 454 条 REJECTED、0 条 accepted。
    //
    // 改成 flags 为空后的强度：反而**高于**旧的 metadata-only 检查。完整校验会读
    // 可执行哈希、资源封印，并核对运行中代码与磁盘签名一致（防运行后替换）。
    // ad-hoc 签名不受影响——ad-hoc 只是没有可信时间戳/证书链，签名本身是完整自洽的；
    // 实测 /Applications 与 Xcode 产物两种 ad-hoc 布局都返回 0。
    //
    // 仍存在的边界（与 XPC-1 同一取舍；P1-1d 收紧后的口径）：requirement 只有
    // identifier，没有 team id / anchor apple，伪客户端要冒充，Release 下必须
    // 先能写 /Applications 或挂载 /Volumes（~/Applications 与任意目录的 Xcode
    // 产物根均已移出 Release 允许根，DEBUG 构建另认 Build/Products 根）。
    // 更彻底的收紧是发布链路统一 Developer ID + 公证（发布策略决定，不在本次
    // 修复范围），以及 Helper 对内核二进制做哈希校验（后续立项项，当前依赖
    // canonical path + 完整签名校验承担：被替换后运行中代码校验会失败）。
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
        // 带上 OSStatus：这一关曾经因为「只打一句未通过」而让 -67070 藏了整整一天。
        log("isAuthorizedClient: REJECTED pid \(pid) — identifier 检查未通过 (status=\(identifierStatus), path=\(clientPath))")
        return false
    }

    log("isAuthorizedClient: accepted pid \(pid): \(clientPath) hardened=\(kClientRequirementHardened)")
    return true
}

/// 归一化客户端路径（2026-10-14 审查中-12 安全部分）。顺序沿用
/// `isAllowedKernelPath` 的既有惯用法：先 `standardizingPath` 折叠 `..`/`~`，
/// 再 `resolvingSymlinksInPath` 解开软链，两步之后都不允许残留 `..`。
/// 这样 `/Applications/../tmp/evil/ClashHalo.app`、以及指向伪造 bundle 的软链，
/// 都会在参与比对之前现出真实位置。
private func canonicalClientPath(_ path: String) -> String? {
    let std = (path as NSString).standardizingPath
    guard !std.contains("..") else { return nil }
    let resolved = (std as NSString).resolvingSymlinksInPath
    guard !resolved.contains("..") else { return nil }
    return resolved
}

/// 允许的 bundle 父目录（入参已小写）。刻意不只认 `/Applications`：
/// Debug 验证流程是直接 `open` Xcode 产物目录里的 App（`Scripts/build-debug.sh`
/// → `<repo>/.build/Build/Products/Debug/ClashHalo.app`），用户也可能从挂载的
/// DMG 里直接运行；把这些真客户端锁在 Helper 之外，比伪造路径的危害大得多。
/// 所以这里认的是「安装根的形状」而非某台机器的绝对路径（AGENTS.md：断言不得
/// 依赖开发机的实时状态）。归一化 + 结构锚定已经把「任意目录塞一个同名 bundle」
/// 堵到只剩这几个根。
///
/// P1-1 收紧后的允许根口径：Release 只认 `/Applications` 与 `/Volumes/<卷>`
/// 一层（保留 DMG 直跑）；Xcode 产物根仅 DEBUG 放行。原第三根「控制台用户
/// ~/Applications」移除（P1-1a）：git 追溯它与整份白名单同批引入（4665602），
/// 无独立产品理由，且用户免管理员即可创建，是与 /Applications 等价的
/// 伪客户端跳板（本机 ~/Applications 已确认无真客户端 bundle）。
private func isAllowedBundleParent(_ lowercasedParent: String) -> Bool {
    let p = lowercasedParent
    if p == "/applications" { return true }
    let comps = p.split(separator: "/", omittingEmptySubsequences: true)
    // P0-1: /Volumes is deliberately NOT an install root. A normal user can
    // mount an arbitrary disk image there and place an ad-hoc-signed app with
    // the same identifier. The DMG first-run script copies the app to
    // /Applications before Helper installation, so real users never need this
    // root.
    #if DEBUG
    // Xcode 产物布局 …/Build/Products/{Debug,Release}：仅 DEBUG 放行（P1-1b），
    // Release 产物只应出现在 /Applications 或挂载卷里。残余边界（P1-1c，仅
    // DEBUG 形态）：`/x/Build/Products/Debug` 这类 5 段浅路径（comps.count>=5
    // + hasSuffix 即过）在 DEBUG 构建下仍可构造——DEBUG 只跑开发机，接受；
    // Release 下该分支整体不存在，洞随之关闭。
    if comps.count >= 5,
       p.hasSuffix("/build/products/debug") || p.hasSuffix("/build/products/release") { return true }
    #endif
    // 原「控制台用户 ~/Applications」分支已移除（P1-1a）：用户免管理员即可
    // 创建该目录，是与 /Applications 等价的伪客户端跳板；真客户端只从
    // /Applications 或（DEBUG）Xcode 产物目录运行。
    return false
}

/// True only for a genuine ClashHalo app bundle root path sitting at an allowed
/// install root — 不是「路径里含有该子串」，也不是任意目录下的同名 bundle。
private func isClashAppBundlePath(_ path: String) -> Bool {
    guard let p = canonicalClientPath(path) else { return false }
    let comps = p.lowercased().split(separator: "/", omittingEmptySubsequences: true)
    // 至少两段：根目录下的裸 `/ClashHalo.app` 一律拒
    guard comps.count >= 2, let last = comps.last,
          last == "clashhalo.app" || last == "clashpow.app" else { return false }
    return isAllowedBundleParent("/" + comps.dropLast().joined(separator: "/"))
}

/// True only for an executable inside ClashHalo.app/Contents/MacOS/ at an
/// allowed install root. 旧实现是裸 `contains`，`/tmp/evil/ClashHalo.app/
/// Contents/MacOS/x` 就能冒充客户端；现在要求这四段正好落在路径末尾，
/// 可执行名之后不得再有任何分量。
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
/// in (root-owned console at boot), in which case there is nothing to repair to.
/// Shared by `consoleRepairTarget()` and the client-path allowlist so both
/// agree on who "the logged-in user" is.
private func consoleUser() -> (uid: uid_t, home: String)? {
    var st = stat()
    guard stat("/dev/console", &st) == 0, st.st_uid != 0,
          let pw = getpwuid(st.st_uid) else { return nil }
    let home = String(cString: pw.pointee.pw_dir)
    guard home.hasPrefix("/") else { return nil }
    return (st.st_uid, home)
}

/// The console user's uid plus their canonical ClashHalo data directory.
func consoleRepairTarget() -> (uid: uid_t, dir: String)? {
    guard let u = consoleUser() else { return nil }
    return (u.uid, u.home + "/Library/Application Support/ClashHalo")
}

/// 行扫描 console user 的 config.yaml，回答「配置里 TUN 是否未开启」。
/// 返回值语义：
/// - `true`  —— tun.enable 非 true（未写该键视为 mihomo 默认 false，TUN 关）；
/// - `false` —— tun.enable 明确为 true；
/// - `nil`   —— 配置读不到 / 无法判定（此时不得清理 UP 接口，宁漏不误伤）。
/// 供 cleanupTUNResidual 的 UP 分支做写点自证（P1-2）：僵尸定义 =
/// 配置关 + 接口 UP + 固定设备名 kPinnedTunDevice，这里只提供「配置关」证据，
/// UP / 设备名判定在 ProxyManager。行扫描口径与 EngineControl.scalar /
/// YamlScalar 一致：只认无缩进的顶层 `tun:` 块，`#` 前须空白才算注释；
/// 不引入完整 YAML parser。
private func configSaysTunDisabled() -> Bool? {
    guard let target = consoleRepairTarget() else { return nil }
    guard let text = try? String(contentsOfFile: target.dir + "/config.yaml", encoding: .utf8) else { return nil }
    var inTunBlock = false
    var enableTrue: Bool? = nil   // nil = tun 块内未写 enable（mihomo 默认 false）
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
        // CFG-15 口径的简化版：`#` 前须空白才是注释，引号内的 # 是数据；
        // enable 只会是字面量，剥引号后比对 true/false 足够。
        if let hash = v.range(of: " #") { v = String(v[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces) }
        let bare = v.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        if bare.lowercased() == "true" { enableTrue = true }
        else if bare.lowercased() == "false" { enableTrue = false }
    }
    return enableTrue != true
}

/// Only permit launching a binary at the canonical ClashHalo kernel path.
/// XPC-1 收紧（2026-11-15 审计）：
/// - 先 `resolvingSymlinksInPath` 解开软链再比对——旧实现只 standardizingPath，
///   中间目录软链（…/bin → /tmp/evil）可把 root 执行指向任意二进制；
/// - 锚定 console user 的 home 做精确全等，不再后缀匹配任意用户的 home
///   （快速切换用户时非控制台会话的内核启动会被拒，与 chown 修复同一权威）；
/// - ClashPow 旧数据目录后缀保留（迁移兼容）；
/// - 末段软链拒绝保留：内核二进制本身不得是符号链接，即使指向合法位置。
func isAllowedKernelPath(_ path: String) -> Bool {
    let std = (path as NSString).standardizingPath
    guard !std.contains("..") else { return false }
    let fm = FileManager.default
    // 末段软链检查在解引用之前做（attributesOfItem 是 lstat 语义）。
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

/// helper.log 写入锁：尺寸闸是读-改-写，log() 会被多条 XPC 线程并发调用，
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
        // 尺寸闸（F10，实测 17MB/9 天无轮转）：>5MB 时截断保留尾部 ~1MB。
        // GUI app.log 是 2MB 清零式；Helper 侧保留尾部，事故后最近现场仍可回看。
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

/// 写一个 sysctl 键（`sysctl -w key=value`），退出码 0 为成功，失败记日志。
/// setGatewayMode 的正写/回滚与 handleClientExit 的死亡清理共用。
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
    /// that never enabled anything cannot clobber user DNS / proxy / kernels,
    /// and so the cleanup fires the right subset (v1.0.20).
    fileprivate static var stateMihomoStarted = false
    fileprivate static var stateProxyOn = false
    fileprivate static var stateGatewayOn = false
    /// Mixed-port of the last proxy this helper wrote (0 = forgotten, e.g.
    /// after a helper restart). Client-death cleanup uses it to scope the
    /// reality check to OUR proxy: the unscoped any-loopback match would also
    /// wipe a co-resident proxy app's settings when only our client died.
    fileprivate static var stateLastProxyPort = 0
    fileprivate static let stateLock = NSLock()

    fileprivate static func setState(_ apply: (inout Bool, inout Bool, inout Bool) -> Void) {
        stateLock.lock(); defer { stateLock.unlock() }
        apply(&stateMihomoStarted, &stateProxyOn, &stateGatewayOn)
    }

    /// Arm the client-death watchdog for the connection currently being served.
    /// Called from every state-mutating XPC method — the PID that turned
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

        // Terminate any tracked process first. Poll instead of a fixed sleep —
        // the common restart case (process already exited via REST shutdown)
        // must not pay a latency penalty.
        if let existing = Self.mihomoProcess, existing.isRunning {
            existing.terminate()
            let deadline = Date().addingTimeInterval(0.5)
            while existing.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if existing.isRunning { kill(existing.processIdentifier, SIGKILL) }
        }
        Self.mihomoProcess = nil

        // P1-7: only reap kernels launched from our own root repository. A
        // co-resident mihomo owned by another client is not ours to signal.
        terminateOwnedRootKernelsLocked()

        // Ownership repair (mihomo incident 2026-09-12, defect 5.2): a root
        // session leaves cache.db / providers/ / ruleset/ / ui/ owned by root,
        // so the next user-mode kernel — started whenever the app comes up
        // before this helper is reachable — dies on permission denied and
        // silently loses store-selected / GEO updates. Root ignores ownership,
        // so returning the tree to the console user before every root spawn
        // keeps both identities working from one owner set.
        //
        // This is a root chown primitive driven by an XPC-reachable argument
        // and client authorization here is deliberately loose, so the repair
        // never touches the caller's path string beyond validating it: the
        // target is rebuilt from the passwd database and the request must
        // match it exactly. Mid-path `..`, intermediate symlinks and the fast
        // user-switch case (A running in background while B holds the
        // console — repairing A's tree to B would hand over A's data) all
        // fail the equality and are skipped with a log line. Owner only,
        // never group: /dev/console's gid is no authority on the tree's
        // group semantics. A stat first: correct owner (the overwhelmingly
        // common case) skips the recursive walk entirely, keeping the
        // critical section far from the GUI's 8s XPC timeout.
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
            // Hard size cap: the 2026-09-12 incident burned 63 GB in one hour
            // of `batch read packet` error spam. This is a cap AT SPAWN, not a
            // rolling cap — in-session storms are the app watchdog's stop-loss
            // (whose rebuild lands back here); every fresh spawn at least
            // starts from a bounded file.
            let logBytes = ((try? FileManager.default.attributesOfItem(atPath: logFile))?[.size] as? Int64) ?? 0
            if logBytes > 50 * 1024 * 1024 {
                try? handle.truncate(atOffset: 0)
                log("startMihomo: mihomo-root.log over cap, truncated")
            }
            // 追加，不覆盖：`FileHandle(forWritingTo:)` 打开即 offset=0，旧行为
            // 会把上一轮内核的最后几行（退出原因）原地抹掉，于是"内核为什么死"
            // 在日志里永远查不到。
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
            // 启动边界：两轮输出首尾相接时，这一行是唯一的归属证据。
            if let handle = rootLogHandle {
                let stamp = ISO8601DateFormatter().string(from: Date())
                try? handle.write(contentsOf: Data("=== ClashHalo spawn pid=\(process.processIdentifier) at \(stamp) mode=root ===\n".utf8))
            }
            // 反向监视内核：进程退出是事件，不该靠 App 下一次探活去猜。旧实现
            // 里 root 内核安静死掉，Helper 与 App 都没有任何记录。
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
            // Wait up to 0.6s for graceful exit, then SIGKILL.
            // Keep this short: GUI callStopMihomo has a 4s hard timeout; long
            // sleeps here used to make kernel-switch feel frozen.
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
        // P1-7: no global killall. Reap only processes launched from our root
        // repository (covers a helper restart that lost the tracked handle).
        terminateOwnedRootKernelsLocked()
    }

    func stopMihomo(withReply reply: @escaping (Bool) -> Void) {
        log("stopMihomo called")
        // Never block the XPC reply path longer than necessary — run stop work
        // and reply as soon as killall returns. GUI side also has a hard timeout.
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

        // 半失败处理（XPC-5）：旧实现第二个 sysctl 失败仍记 gateway=enabled，
        // 留下 v4 开 / v6 关的半开转发且死亡清理被错误记账掩盖。
        // 现在：开启半失败 → 回滚已写入项；记账反映真实系统状态而非请求值——
        // 回滚干净记 false；回滚不彻底（或关闭不彻底）仍有转发开着，记 true
        // 交客户端死亡清理兜底（与 setSystemProxy「部分失败仍记意图」同一哲学）。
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
    // These prefixes belong to *other* tunnels (Tailscale, ZeroTier, a corporate
    // VPN). The caller discovers them by reading the route table — which means
    // the overwhelming majority of them are routes their owner installed and
    // still manages. That is the hazard this code exists to respect:
    //
    //   A route we did not create is never ours to delete.
    //
    // The previous implementation kept `addedRoutes = <everything the caller
    // asked for>` regardless of whether `route add` had actually created
    // anything, and teardown deleted that whole set. Since the caller harvests
    // the peer's own routes, teardown deleted the peer's own routes: observed in
    // the field as Tailscale subnet routes (10.10.0.0/24, 192.168.30.0/24)
    // vanishing for good — tailscaled only reprograms on a netmap change, so
    // nothing ever put them back, and the next scan could no longer even see the
    // prefixes it had destroyed.
    //
    // Now: install only what is genuinely missing, record only what `route add`
    // actually created, and before deleting re-verify the route still points
    // where we put it. In the common case (peer routes already present) this is
    // a no-op — which is the correct amount of work to do.

    /// Routes this helper created itself, `dest -> iface`. Never populated from
    /// the caller's wish list.
    ///
    /// Persisted, because the helper restarts on every app upgrade and an
    /// in-memory record does not survive it. That is not hypothetical: a
    /// diagnosed machine had `10.10.0.0/24` (its own LAN), `224.0.0.0/4` and
    /// `255.255.255.255/32` installed pointing at a Tailscale utun, the helper
    /// upgraded 22 minutes later, and the record went with it — leaving orphans
    /// that nothing could attribute and nothing ever withdrew. `reclaimOrphans`
    /// covers what was already lost; this keeps it from recurring.
    private static var addedRoutes: [String: String] = {
        (NSDictionary(contentsOfFile: addedRoutesPath) as? [String: String]) ?? [:]
    }()

    private static let addedRoutesPath = "/Library/Application Support/ClashHalo/added-routes.plist"

    /// Mirror `addedRoutes` to disk. Best-effort: a failed write costs the same
    /// orphan risk as the previous in-memory-only behaviour, never worse.
    private static func persistAddedRoutes() {
        let dir = (addedRoutesPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        (addedRoutes as NSDictionary).write(toFile: addedRoutesPath, atomically: true)
    }

    fileprivate static let routesLock = NSLock()

    /// The interface carrying exactly `dest`, nil when nothing routes that
    /// prefix. See `RouteTable` (shared with the app) for why "exactly" is the
    /// whole point.
    private static func routeInterface(exactly dest: String) -> String? {
        RouteTable.interface(exactly: dest)
    }

    /// Run `/sbin/route` with `args`, returning true on exit status 0.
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
        // Orphans first: a prefix that must never point at a tunnel is wrong
        // whether or not we still hold the record that put it there.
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
    /// there — link-only ranges and this machine's own attached subnets.
    ///
    /// This is repair, not bookkeeping: it runs against the route table itself,
    /// so it also catches entries whose provenance record was lost in a helper
    /// restart. Two conditions keep it from touching anything that is not ours:
    /// the route must be *unscoped* (a peer's own routes for these prefixes are
    /// interface-scoped and legitimate — deleting those is precisely the damage
    /// v1.1.9 fixed), and its Gateway column must repeat the interface name,
    /// the shape only `route add -interface` produces. A peer's own entries name
    /// their link (`link#32`) and are left alone.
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

            // Deleting is only half the repair. The tunnel route *replaced* the
            // NIC's own subnet route (observed: en0 held 10.10.0.20/24 while the
            // table's only 10.10.0.0/24 entry pointed at a utun), so withdrawing
            // it without checking can leave the LAN with no route at all — a
            // worse outcome than the hijack. Put the prefix back on the interface
            // that is actually attached to it, and only if nothing else picked it
            // up in the meantime.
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
    /// 返回值语义约定（P1-8）：`false` 只代表「确证存在且属于本应用的写操作
    /// 失败」；**拒绝是正确防护而不是失败**——链路专用前缀与本机直连网段指向
    /// 隧道等于凭空制造劫持（`PeerRouteGuard.isForbidden` 判定，Helper 侧二次
    /// 拦截，对齐 GUI 侧 `Coexistence.routesByInterface`）。拒绝计入 refused
    /// 计数与被拒明细日志、不计入 failed、不影响返回值，供 GUI 归属追踪对账。
    func setupExcludeRoutes(_ routes: [String: String], withReply reply: @escaping (Bool) -> Void) {
        Self.routesLock.lock()
        defer { Self.routesLock.unlock() }

        var installed = 0, present = 0, failed = 0, refused = 0
        var refusedList = [String]()
        var stillOurs = [String: String]()

        // Repair first: whatever the caller wants, prefixes that must never point
        // at a tunnel get taken back — including orphans from a previous process.
        let table = RouteTable.current()
        let reclaimed = Self.reclaimOrphanedPeerRoutes(in: table)

        // The caller applies the same rule (see `Coexistence.routesByInterface`);
        // enforcing it again here is what makes it true of the system rather than
        // of one code path. An older GUI talking to this helper cannot reintroduce
        // the LAN hijack.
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
                // 撤回失败不能丢记账（F13）：旧实现无论删成功与否都用 stillOurs
                // 重建 addedRoutes，删失败的路由从此无主、再也撤不回。保留交下轮。
                log("setupExcludeRoutes: 撤回 \(dest) -> \(iface) 失败，保留记账交下轮")
                stillOurs[dest] = iface
                failed += 1
            }
        }

        for (dest, iface) in acceptedRoutes {
            if let current = RouteTable.interface(exactly: dest, in: table) {
                if current == iface {
                    // The peer installed it and still owns it. Nothing to do —
                    // and nothing to record, or teardown would delete theirs.
                    present += 1
                    // Carry a prior self-install forward so we can still withdraw it.
                    if Self.addedRoutes[dest] == iface { stillOurs[dest] = iface }
                    continue
                }
                if current != kPinnedTunDevice {
                    // Someone else's route. Whatever it is doing, it is not ours
                    // to override — that judgement is what destroyed peer routes.
                    log("setupExcludeRoutes: \(dest) 由 \(current) 承载（期望 \(iface)），非本应用所有，保持不动")
                    present += 1
                    continue
                }
                // Our own TUN grabbed the peer's prefix — auto-route beat the
                // exclusion. This one *is* ours to correct: take it back, and
                // record it so teardown returns it rather than leaving our
                // override behind.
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
        // 写点自证（P1-2）：UP 接口只有「配置关 + 固定设备名」双证据才允许清理
        // （僵尸定义 = 配置关 + UP + pin 名）。这里先读 console user 的 config.yaml
        // 取「配置关」证据，UP / 设备名判定在 ProxyManager 分支内二次断言——
        // GUI 的门会回归，Helper 写点必须自己成立（AGENTS.md 系统级写点自证）。
        // downed 接口路径不受影响：DOWN 的 198.18 utun 只可能是残留，见
        // ProxyManager 的清理资格注释。
        let tunDisabled = configSaysTunDisabled()
        switch tunDisabled {
        case .some(true):
            break
        case .some(false):
            log("cleanupTUNResidual: config.yaml tun.enable=true，UP 接口清理被自证拦下（宁漏不误伤）")
        case .none:
            log("cleanupTUNResidual: config.yaml 读不到/无法判定，UP 接口清理被自证拦下（宁漏不误伤）")
        }
        // Route-table mutations share the lock with setupExcludeRoutes /
        // cleanupAllExcludeRoutes so we never delete routes while another call
        // is injecting them. ifconfig down/IP-delete themselves are sequential
        // underneath; the GUI gates this on hasDownedMihomoTun so it only runs
        // when a mihomo utun residue actually exists.
        Self.routesLock.lock()
        let ok = ProxyManager.cleanupTUNResidual(configTunDisabled: tunDisabled)
        Self.routesLock.unlock()
        reply(ok)
    }
}

class HelperDelegate: NSObject, NSXPCListenerDelegate {
    /// Tracks active connections per client PID. Cleanup only fires when a
    /// client's LAST connection closes AND the process is confirmed gone —
    /// this prevents short-lived one-shot connections (setGatewayMode,
    /// verifyConnectivity) from triggering false cleanup while the app is
    /// still running with other active connections.
    private static var activeConnections: [Int32: Int] = [:]
    private static let connLock = NSLock()

    // MARK: Client process watchdog (v1.0.20)
    //
    // The connection-invalidation cleanup below only fires when a connection
    // happens to be open at client-death time. The GUI talks to this helper
    // almost exclusively over throwaway connections that live ~50ms per call,
    // so a force-quit usually happened with ZERO open connections — the helper
    // never noticed, and root mihomo / system proxy / tunnel DNS leaked until
    // the network broke. A kqueue NOTE_EXIT source on the client PID fires on
    // ANY death (force quit included), independent of connection state. Armed
    // by every state-mutating call; cleanup itself is state-gated.
    private static var clientWatch: DispatchSourceProcess?
    private static var watchedPid: Int32 = 0
    /// Most recent accepted connection (any pid) — takeover signal: a fresh
    /// live client after the watched pid died means a relaunched app now owns
    /// the kernel/proxy state, so death-cleanup must stand down.
    private static var lastSeenClient: (pid: Int32, at: Date) = (0, .distantPast)

    static func armClientWatch(pid: Int32) {
        connLock.lock(); defer { connLock.unlock() }
        if watchedPid == pid, clientWatch != nil { return }
        clientWatch?.cancel()
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit,
                                                   queue: DispatchQueue.global())
        src.setEventHandler {
            log("clientWatch: watched pid \(pid) exited")
            // Same grace the invalidation path uses: give an immediate relaunch
            // (app update / crash-restart) time to reconnect and take over.
            // Ownership/once-only checks live inside handleClientExit so both
            // entry points are guarded identically.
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

        // Increment active connection count for this client
        Self.connLock.lock()
        Self.activeConnections[clientPid, default: 0] += 1
        Self.lastSeenClient = (clientPid, Date())
        Self.connLock.unlock()

        // Arm the death watchdog for ANY authenticated client, not just after a
        // state-mutating call (v1.0.21). If the helper restarts mid-session (its
        // own upgrade), the previously-armed watch is gone with the old process;
        // without re-arming here, a later force-quit would go entirely unnoticed
        // and leak proxy/DNS/root-kernel. Safe to arm broadly because
        // handleClientExit is reality-gated and no-ops when nothing needs undoing.
        //
        // Re-arming rides on whatever the GUI does next. Its status poll dropped
        // from 5 s to 60 s in v1.1.10 (it was costing ~17k signature validations a
        // day and observing nothing), so the unwatched window after a helper
        // restart is now up to a minute rather than five seconds. That window is
        // the helper's own upgrade, which the GUI drives and immediately follows
        // with privileged calls — each of which arms this too.
        Self.armClientWatch(pid: clientPid)

        newConnection.invalidationHandler = {
            log("Connection invalidated from pid \(clientPid)")

            // Decrement; only proceed to cleanup check if this was the last connection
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

            // Last connection closed — wait and re-verify the process is actually gone.
            // 2s grace handles the gap between one-shot connection teardown and a
            // potential immediately-following new connection from the same client.
            DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) {
                // Re-check: a new connection may have opened during the grace window
                Self.connLock.lock()
                let reopened = (Self.activeConnections[clientPid] ?? 0) > 0
                Self.connLock.unlock()
                guard !reopened else {
                    log("pid \(clientPid) reopened a connection during grace. Skipping cleanup.")
                    return
                }
                // kill(pid, 0) sends a null signal to detect process existence.
                // Since helper runs as root, EPERM will not be returned if process exists,
                // so any non-zero return means the process is gone (ESRCH).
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
    /// separately, so without this the teardown fired once *per connection* —
    /// observed 2–3 times per exit, and with reality-based gating every repeat
    /// re-detected the loopback proxy and disabled it again.
    private static var cleanedPids: [Int32] = []

    /// True when a newer session already owns the system state: some connection
    /// is open, or a *different* client pid was seen recently and is still alive.
    ///
    /// Both cleanup paths must consult this. Previously only the watchdog did,
    /// so the connection-invalidation path could run a dead session's teardown
    /// after the replacement app had already connected — disabling the system
    /// proxy the *live* session had just enabled (observed in helper.log:
    /// `armClientWatch: watching pid 40860` at 15:12:27, then cleanup for the
    /// dead pid 40101 disabling the proxy twice at 15:12:30/31).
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

    /// Whether a root-owned `mihomo` is running. Only this helper can spawn one
    /// (root start goes exclusively through `startMihomo`), so a root-owned
    /// kernel surviving its dead client is by definition our orphan — the
    /// reality-based counterpart to the `stateMihomoStarted` session flag.
    private static func isRootMihomoRunning() -> Bool {
        !ownedRootKernelPIDs().isEmpty
    }

    fileprivate static func handleClientExit(pid: Int32) {
        // Guard 1 — once per pid. Every connection of a dying client invalidates
        // independently, so this is otherwise entered several times per exit.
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

        // Guard 2 — never tear down state a newer, live session owns.
        guard !newerSessionOwnsState(deadPid: pid) else {
            log("handleClientExit for pid \(pid): newer session active — skip")
            return
        }

        // Snapshot + clear session state atomically: cleanup runs at most once
        // per session (both the watchdog and the invalidation path funnel here),
        // and only reverts what this helper actually set — a session that never
        // enabled anything must not clobber user DNS / proxy / foreign kernels.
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

        // Reality checks (v1.0.21). The in-memory session flags above are per
        // helper *process* — they are lost whenever the helper restarts, most
        // notably right after its own upgrade, mid-user-session. Relying on them
        // alone meant a force-quit after such a restart left a stale loopback
        // system proxy pointing at a dead kernel (total blackout) and an orphan
        // root mihomo. So each destructive step is additionally gated on an
        // observable fact that can only be true if we (or a dead local proxy)
        // caused it — never on user-owned configuration.
        Helper.stateLock.lock()
        let rememberedPort = Helper.stateLastProxyPort
        Helper.stateLock.unlock()
        // Port-scoped reality check: a loopback proxy is "ours to clear" only
        // when it points at the port we last wrote. The unscoped any-loopback
        // match would also wipe a co-resident proxy app's settings (Surge /
        // ClashX on their own port) when only OUR client died — the same
        // unasserted-ownership class as the fake-ip DNS incident. Unscoped
        // remains only as the amnesiac fallback (helper restarted, forgot the
        // port), where the anti-blackout guarantee takes priority.
        let loopbackProxyLive = ProxyManager.anyServiceProxiesToLoopback(
            port: rememberedPort > 0 ? rememberedPort : nil)
        let orphanRootKernel = isRootMihomoRunning()
        let cleanProxy = hadProxy || loopbackProxyLive
        let cleanKernel = hadMihomo || orphanRootKernel

        guard cleanKernel || cleanProxy || hadGateway else {
            log("handleClientExit for pid \(pid): no helper-owned state — nothing to clean")
            return
        }

        // Re-check takeover *after* the reality probes above: those fork
        // networksetup per service plus pgrep and take hundreds of ms — a
        // window in which a replacement app can connect. Observed live: a
        // quit+relaunch cycle lost the 2 s grace by 0.2 s (dead pid's cleanup
        // passed Guard 2 at 12:40:07.6; the relaunched app's first XPC landed
        // 12:40:07.8), and the killall safety net below then reaped the new
        // client's freshly-spawned root kernel ~2 s after it came up. Any
        // connection, or a recent *live* different client, at this point owns
        // the state the steps below would destroy — stand down entirely.
        guard !newerSessionOwnsState(deadPid: pid) else {
            log("handleClientExit for pid \(pid): newer session appeared during cleanup — stand down")
            return
        }

        log("handleClientExit for pid \(pid): cleaning (mihomo=\(hadMihomo)/orphanRoot=\(orphanRootKernel) proxy=\(hadProxy)/loopbackLive=\(loopbackProxyLive) gateway=\(hadGateway))")

        // 1. Stop mihomo process first (fast, reliable, and does not depend on system configuration locks)
        if cleanKernel {
            Helper.stopMihomoInternal()
        }

        // 1.5. Cleanup static routes (internal no-op when none were injected)
        Helper.routesLock.lock()
        Helper.cleanupAllExcludeRoutesInternal()
        Helper.routesLock.unlock()

        // 2. Disable system proxy. A loopback proxy with no kernel behind it is
        //    the blackout condition — clear it regardless of session memory.
        if cleanProxy {
            let proxyReset = ProxyManager.setSystemProxy(enabled: false, port: 7890)
            log("handleClientExit: system proxy disabled (\(proxyReset))")
        }

        // 3./4. Both of these are self-gating no-ops when there is nothing to
        //       undo (cleanupTUNResidual finds no DOWNED 198.18 utun;
        //       restoreDNSIfTunnelPinned finds no tunnel-pinned resolver), so
        //       run them unconditionally rather than behind session memory —
        //       that is exactly the state a restarted helper cannot remember.
        //       downedOnly spares healthy co-resident VPN tunnels (Shadowrocket
        //       etc.) that share the 198.18.x range.
        Thread.sleep(forTimeInterval: 0.3)   // let the kernel reap the utun first
        Helper.routesLock.lock()
        _ = ProxyManager.cleanupTUNResidual(downedOnly: true)
        Helper.routesLock.unlock()
        let dnsReport = ProxyManager.restoreDNSIfTunnelPinned()
        log("handleClientExit: tunnel-pinned DNS 恢复结果：\(dnsReport.summary)")
        if !dnsReport.allClear {
            // 有服务没恢复干净：系统 DNS 可能仍钉在 198.18.x 上，正是断网形态。
            // Helper 侧刻意不再兜底写公网 DNS（会践踏用户自己的自定义 DNS），
            // 只把现场记全，交 GUI 下次启动的 sweep 续修。
            log("handleClientExit: DNS 未完全恢复 failed=\(dnsReport.failed) unreadable=\(dnsReport.unreadable)，需 GUI 侧 sweep 续修")
        }

        // 5. Disable IP Forwarding (v4 + v6 — XPC-5: 旧实现只关 v4，
        //    网关开过之后 v6 转发永久残留)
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
