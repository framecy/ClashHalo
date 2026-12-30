import Foundation
import Darwin

// MARK: - Paths & errors

enum MCPTransportPaths {
    static var appSupportDir: String { NSHomeDirectory() + "/Library/Application Support/ClashHalo" }
    static var runDir: String { appSupportDir + "/run" }
    static var socketPath: String {
        let preferred = runDir + "/mcp.sock"
        // sockaddr_un.sun_path is 104 bytes on macOS; fall back to a short
        // per-uid path when the home directory is unusually long.
        if preferred.utf8.count < 104 { return preferred }
        return "/tmp/clashhalo-mcp-\(getuid())/mcp.sock"
    }
    static var auditLogPath: String { NSHomeDirectory() + "/Library/Logs/ClashHalo/mcp-audit.jsonl" }
    static var appLogPath: String { NSHomeDirectory() + "/Library/Logs/ClashHalo/app.log" }
    static var operationsFilePath: String { appSupportDir + "/mcp-operations.json" }
}

enum MCPTransportError: Error, LocalizedError {
    case socket(String)

    var errorDescription: String? {
        switch self {
        case .socket(let message): return message
        }
    }
}

// MARK: - Low-level socket helpers

private func writeAllFD(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { raw -> Bool in
        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return true }
        var offset = 0
        while offset < raw.count {
            let n = write(fd, base + offset, raw.count - offset)
            if n > 0 { offset += n; continue }
            if errno == EINTR { continue }
            return false
        }
        return true
    }
}

private func setNoSigPipe(_ fd: Int32) {
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
}

/// Blocks a background queue until an async core call returns. Safe because
/// transports only call this from connection queues, never the main thread.
private final class MCPResultBox<T>: @unchecked Sendable {
    var value: T?
}

private func awaitCore(_ core: MCPServerCore, line: String, context: MCPSessionContext) -> String? {
    let box = MCPResultBox<String>()
    let sem = DispatchSemaphore(value: 0)
    Task {
        box.value = await core.handle(line, context: context)
        sem.signal()
    }
    sem.wait()
    return box.value
}

/// 记录仍在服务的连接，停止时能把它们一起断开。
///
/// 关闭 fd 和断开 fd 必须在同一把锁里：fd 号关闭后会立即被系统复用，
/// 停止流程可能因此断开别人的连接。
final class MCPConnectionRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var fds: Set<Int32> = []
    private var closed = true

    var isClosed: Bool { lock.withLock { closed } }

    func open() { lock.withLock { closed = false } }

    /// 已经停止时返回 false，调用方不得再服务这个连接。
    func add(_ fd: Int32) -> Bool {
        lock.withLock {
            guard !closed else { return false }
            fds.insert(fd)
            return true
        }
    }

    func close(_ fd: Int32) {
        lock.withLock {
            fds.remove(fd)
            _ = Darwin.close(fd)
        }
    }

    func disconnectAll() {
        lock.withLock {
            closed = true
            for fd in fds { _ = Darwin.shutdown(fd, SHUT_RDWR) }
        }
    }
}

// MARK: - Audit file sink

final class MCPFileAuditSink: MCPAuditSink, @unchecked Sendable {
    private let path: String
    private let maxBytes: UInt64
    private let queue = DispatchQueue(label: "com.clashhalo.mcp.audit", qos: .utility)

    init(path: String = MCPTransportPaths.auditLogPath, maxBytes: UInt64 = 5 * 1024 * 1024) {
        self.path = path
        self.maxBytes = maxBytes
    }

    /// 等待已提交的记录写完（测试用）。
    func flush() { queue.sync {} }

    func record(_ entry: MCPAuditEntry) {
        let path = self.path
        let maxBytes = self.maxBytes
        queue.async {
            guard let data = try? JSONEncoder().encode(entry) else { return }
            let dir = (path as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            var line = data
            line.append(0x0A)
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.uint64Value ?? 0
            if size + UInt64(line.count) > maxBytes {
                try? FileManager.default.removeItem(atPath: path + ".1")
                try? FileManager.default.moveItem(atPath: path, toPath: path + ".1")
            }
            if let handle = FileHandle(forWritingAtPath: path) {
                handle.seekToEndOfFile()
                handle.write(line)
                try? handle.close()
            } else {
                try? line.write(to: URL(fileURLWithPath: path), options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            }
        }
    }
}

// MARK: - UDS server (stdio bridge channel)

final class MCPUDSServer: @unchecked Sendable {
    let path: String
    private let core: MCPServerCore
    private let queue = DispatchQueue(label: "com.clashhalo.mcp.uds", qos: .userInitiated)
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?
    private let connections = MCPConnectionRegistry()

    init(path: String, core: MCPServerCore) {
        self.path = path
        self.core = core
    }

    func start() throws {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw MCPTransportError.socket("socket: \(String(cString: strerror(errno)))")
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < sunPathSize else {
            close(fd)
            throw MCPTransportError.socket("socket path too long: \(path)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
            raw[pathBytes.count] = 0
        }
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw MCPTransportError.socket("bind \(path): \(message)")
        }
        chmod(path, 0o600)
        guard listen(fd, 16) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            unlink(path)
            throw MCPTransportError.socket("listen: \(message)")
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        listenFD = fd
        connections.open()

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.acceptPending() }
        src.setCancelHandler { close(fd) }
        source = src
        src.resume()
    }

    func stop() {
        connections.disconnectAll()
        source?.cancel()
        source = nil
        listenFD = -1
        unlink(path)
    }

    private func acceptPending() {
        while !connections.isClosed {
            let cfd = accept(listenFD, nil, nil)
            if cfd < 0 { break }
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(cfd, &uid, &gid) == 0, uid == getuid() else {
                close(cfd)
                continue
            }
            // Accepted sockets can inherit O_NONBLOCK from the listener on
            // macOS; a non-blocking read returns EAGAIN before the next line
            // arrives and would drop a live stdio session. Force blocking mode.
            let cflags = fcntl(cfd, F_GETFL, 0)
            _ = fcntl(cfd, F_SETFL, cflags & ~O_NONBLOCK)
            setNoSigPipe(cfd)
            guard connections.add(cfd) else { close(cfd); break }
            DispatchQueue.global(qos: .userInitiated).async { [self] in serve(fd: cfd) }
        }
    }

    private func serve(fd: Int32) {
        defer { connections.close(fd) }
        let context = MCPSessionContext(
            id: "uds-" + UUID().uuidString,
            transport: "uds",
            clientLabel: "local-shim",
            scopes: [.observe, .simulate, .operate, .privileged],
            isRemote: false)
        var buffer = Data()
        let chunkSize = 64 * 1024
        while !connections.isClosed {
            var chunk = [UInt8](repeating: 0, count: chunkSize)
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 {
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                break
            }
            buffer.append(contentsOf: chunk[0..<n])
            while let newline = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: buffer.startIndex..<newline)
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let line = String(data: lineData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty else { continue }
                if connections.isClosed { return }
                if let response = awaitCore(core, line: line, context: context) {
                    if !writeAllFD(fd, Data((response + "\n").utf8)) { return }
                }
            }
            if buffer.count > 4 * 1024 * 1024 { return }
        }
    }
}

// MARK: - HTTP server (Streamable HTTP, POST /mcp only)

final class MCPHTTPServer: @unchecked Sendable {
    let port: Int
    let allowLAN: Bool
    private let core: MCPServerCore
    private let tokens: MCPTokenDirectory
    private let localIPs: @Sendable () -> Set<String>
    private let queue = DispatchQueue(label: "com.clashhalo.mcp.http", qos: .userInitiated)
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?
    private let connections = MCPConnectionRegistry()
    private(set) var running = false
    private let sessionLock = NSLock()
    private var sessionOwners: [String: String] = [:]
    private var sessionOrder: [String] = []
    private static let maxTrackedSessions = 4096

    init(port: Int, allowLAN: Bool, core: MCPServerCore, tokens: MCPTokenDirectory,
         localIPs: @escaping @Sendable () -> Set<String>) {
        self.port = port
        self.allowLAN = allowLAN
        self.core = core
        self.tokens = tokens
        self.localIPs = localIPs
    }

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw MCPTransportError.socket("socket: \(String(cString: strerror(errno)))")
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr = in_addr(s_addr: allowLAN ? 0 : inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw MCPTransportError.socket("bind port \(port): \(message)")
        }
        guard listen(fd, 16) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw MCPTransportError.socket("listen: \(message)")
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        listenFD = fd
        connections.open()
        running = true

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.acceptPending() }
        src.setCancelHandler { close(fd) }
        source = src
        src.resume()
    }

    func stop() {
        connections.disconnectAll()
        running = false
        sessionLock.lock()
        sessionOwners.removeAll()
        sessionOrder.removeAll()
        sessionLock.unlock()
        source?.cancel()
        source = nil
        listenFD = -1
    }

    /// Checks session ownership for a Bearer-authenticated request.
    /// Returns the canonical session ID to use, or nil if the supplied
    /// `Mcp-Session-Id` is unknown or owned by a different token.
    private func resolveSession(headerSession: String?, tokenID: String, isInitialize: Bool) -> String? {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        if let sid = headerSession, !sid.isEmpty {
            if isInitialize {
                if sessionOwners[sid] == nil {
                    sessionOrder.append(sid)
                }
                sessionOwners[sid] = tokenID
                trimSessionsLocked()
                return sid
            }
            guard sessionOwners[sid] == tokenID else { return nil }
            return sid
        }
        let sid = "http-" + UUID().uuidString
        sessionOrder.append(sid)
        sessionOwners[sid] = tokenID
        trimSessionsLocked()
        return sid
    }

    private func trimSessionsLocked() {
        while sessionOrder.count > Self.maxTrackedSessions {
            let oldest = sessionOrder.removeFirst()
            sessionOwners.removeValue(forKey: oldest)
        }
    }

    private func sessionOwner(of sid: String) -> String? {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return sessionOwners[sid]
    }

    private func acceptPending() {
        while !connections.isClosed {
            var peer = sockaddr_in()
            var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &peerLen)
                }
            }
            if cfd < 0 { break }
            let hostOrder = UInt32(bigEndian: peer.sin_addr.s_addr)
            let isRemote = (hostOrder >> 24) != 127
            let cflags = fcntl(cfd, F_GETFL, 0)
            _ = fcntl(cfd, F_SETFL, cflags & ~O_NONBLOCK)
            setNoSigPipe(cfd)
            guard connections.add(cfd) else { close(cfd); break }
            DispatchQueue.global(qos: .userInitiated).async { [self] in serve(fd: cfd, isRemote: isRemote) }
        }
    }

    private func serve(fd: Int32, isRemote: Bool) {
        defer { connections.close(fd) }
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        // Read headers.
        var raw = Data()
        let headerCap = 32 * 1024
        var headerEnd: Range<Data.Index>?
        while raw.count < headerCap {
            var buf = [UInt8](repeating: 0, count: 4096)
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            raw.append(contentsOf: buf[0..<n])
            if let range = raw.range(of: Data("\r\n\r\n".utf8)) {
                headerEnd = range
                break
            }
        }
        guard let end = headerEnd else {
            respond(fd, 400, "Bad Request", body: Self.errorBody("missing or oversized HTTP headers"))
            return
        }
        let headerText = String(data: raw.subdata(in: raw.startIndex..<end.lowerBound), encoding: .utf8) ?? ""
        var lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            respond(fd, 400, "Bad Request", body: Self.errorBody("empty request"))
            return
        }
        lines.removeFirst()
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            respond(fd, 400, "Bad Request", body: Self.errorBody("malformed request line"))
            return
        }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        if method != "POST" {
            respond(fd, 405, "Method Not Allowed", body: Self.errorBody("only POST /mcp is supported"),
                    headers: ["Allow": "POST"])
            return
        }
        if path != "/mcp" {
            respond(fd, 404, "Not Found", body: Self.errorBody("not found"))
            return
        }
        if !MCPHTTPGuard.isAllowedHostHeader(headers["host"], allowLAN: allowLAN, localIPs: localIPs()) {
            respond(fd, 403, "Forbidden", body: Self.errorBody("host not allowed"))
            return
        }
        if !MCPHTTPGuard.isAllowedOrigin(headers["origin"], allowLAN: allowLAN) {
            respond(fd, 403, "Forbidden", body: Self.errorBody("origin not allowed"))
            return
        }
        guard let auth = headers["authorization"], auth.lowercased().hasPrefix("bearer ") else {
            respond(fd, 401, "Unauthorized", body: Self.errorBody("missing bearer token"),
                    headers: ["WWW-Authenticate": "Bearer realm=\"clashhalo\""])
            return
        }
        let token = String(auth.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespaces)
        guard let record = tokens.verify(token: token) else {
            respond(fd, 401, "Unauthorized", body: Self.errorBody("invalid token"),
                    headers: ["WWW-Authenticate": "Bearer realm=\"clashhalo\""])
            return
        }

        if let te = headers["transfer-encoding"], te.lowercased().contains("chunked") {
            respond(fd, 411, "Length Required", body: Self.errorBody("chunked bodies are not supported"))
            return
        }
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let maxBody = 1024 * 1024
        if contentLength < 0 || contentLength > maxBody {
            respond(fd, 413, "Payload Too Large", body: Self.errorBody("body exceeds \(maxBody) bytes"))
            return
        }
        var body = Data(raw[end.upperBound..<raw.endIndex])
        while body.count < contentLength {
            var buf = [UInt8](repeating: 0, count: min(64 * 1024, contentLength - body.count))
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            body.append(contentsOf: buf[0..<n])
        }
        if body.count < contentLength {
            respond(fd, 400, "Bad Request", body: Self.errorBody("incomplete body"))
            return
        }
        body = Data(body.prefix(contentLength))
        guard let bodyText = String(data: body, encoding: .utf8) else {
            respond(fd, 400, "Bad Request", body: Self.errorBody("body is not UTF-8"))
            return
        }

        let parsedBody = (try? JSONValue.decode(Data(bodyText.utf8))) ?? .null
        let isInitialize = parsedBody["method"]?.stringValue == "initialize"
        if let sid = headers["mcp-session-id"], !sid.isEmpty, !isInitialize,
           sessionOwner(of: sid) == nil {
            respond(fd, 404, "Not Found", body: Self.errorBody("unknown or expired session; initialize first"))
            return
        }
        guard let sessionID = resolveSession(headerSession: headers["mcp-session-id"],
                                            tokenID: record.id, isInitialize: isInitialize) else {
            respond(fd, 404, "Not Found", body: Self.errorBody("unknown or expired session; initialize first"))
            return
        }
        let context = MCPSessionContext(
            id: sessionID,
            transport: "http",
            clientName: nil,
            tokenID: record.id,
            clientLabel: record.name,
            scopes: record.scopeSet,
            isRemote: isRemote)
        if connections.isClosed { return }
        let response = awaitCore(core, line: bodyText, context: context)
        let sessionHeader = ["Mcp-Session-Id": sessionID]
        if let response {
            respond(fd, 200, "OK", body: Data(response.utf8), headers: sessionHeader)
        } else {
            respond(fd, 202, "Accepted", body: Data(), headers: sessionHeader)
        }
    }

    private static func errorBody(_ message: String) -> Data {
        Data(JSONValue.object(["error": .string(message)]).compactString().utf8)
    }

    private func respond(_ fd: Int32, _ status: Int, _ reason: String, body: Data = Data(),
                         headers: [String: String] = [:]) {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: application/json; charset=utf-8\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n"
        for (key, value) in headers { head += "\(key): \(value)\r\n" }
        head += "\r\n"
        var out = Data(head.utf8)
        out.append(body)
        _ = writeAllFD(fd, out)
    }
}

// MARK: - stdio bridge (same binary, --mcp-stdio)

enum MCPStdioBridge {
    static func run() -> Never {
        let path = MCPTransportPaths.socketPath
        var fd = connectSocket(path: path)
        if fd < 0 {
            // Launch the app in the background and wait for its socket.
            let bundlePath = Bundle.main.bundlePath
            if bundlePath.hasSuffix(".app") {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                process.arguments = ["-g", "-a", bundlePath]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try? process.run()
                process.waitUntilExit()
            }
            let deadline = Date().addingTimeInterval(15)
            while Date() < deadline {
                fd = connectSocket(path: path)
                if fd >= 0 { break }
                usleep(150_000)
            }
        }
        guard fd >= 0 else {
            let message = "[clashhalo-mcp] 无法连接 ClashHalo（\(path)）。请先启动 ClashHalo，并在「设置 → AI 接入」启用 MCP 服务。\n"
            FileHandle.standardError.write(Data(message.utf8))
            exit(1)
        }
        setNoSigPipe(fd)

        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let data = FileHandle.standardInput.availableData
                if data.isEmpty { break }
                if !writeAllFD(fd, data) { break }
            }
            shutdown(fd, SHUT_WR)
        }

        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let stdout = FileHandle.standardOutput
        while true {
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                break
            }
            _ = try? stdout.write(contentsOf: Data(buffer[0..<n]))
        }
        close(fd)
        exit(0)
    }

    private static func connectSocket(path: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        setNoSigPipe(fd)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            return -1
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
            raw[pathBytes.count] = 0
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc != 0 {
            close(fd)
            return -1
        }
        return fd
    }
}

// MARK: - Service (owns UDS + optional HTTP listeners)

final class MCPService: @unchecked Sendable {
    let udsPath: String
    let port: Int
    let httpEnabled: Bool
    let allowLAN: Bool
    private let core: MCPServerCore
    private let tokenDirectory: MCPTokenDirectory
    private var uds: MCPUDSServer?
    private var http: MCPHTTPServer?
    private(set) var udsRunning = false
    private(set) var httpRunning = false
    private(set) var httpError: String?

    init(provider: MCPDataProvider, tokenDirectory: MCPTokenDirectory, writePolicyBox: MCPWritePolicyBox,
         audit: MCPAuditSink?, approvalSink: MCPApprovalSink? = nil,
         version: String, port: Int, httpEnabled: Bool, allowLAN: Bool,
         approvalTTL: TimeInterval = 300,
         operationsFilePath: String = MCPTransportPaths.operationsFilePath) {
        self.port = port
        self.httpEnabled = httpEnabled
        self.allowLAN = allowLAN
        self.udsPath = MCPTransportPaths.socketPath
        self.tokenDirectory = tokenDirectory
        self.core = MCPServerCore(
            catalog: MCPToolCatalog.default(),
            provider: provider,
            serverInfo: MCPServerInfo(name: "clashhalo", version: version),
            writePolicyBox: writePolicyBox,
            tokenDirectory: tokenDirectory,
            auditSink: audit,
            approvalSink: approvalSink,
            approvalTTL: approvalTTL,
            operationsFileURL: URL(fileURLWithPath: operationsFilePath))
    }

    /// Resolve a pending write approval (called from the app's approval UI).
    func resolveApproval(id: String, approved: Bool) async -> MCPApprovalView? {
        await core.resolveApproval(id: id, approved: approved)
    }

    /// Expire stale pending approvals; returns IDs that transitioned to expired.
    func expireApprovals() async -> Set<String> {
        await core.expireStaleApprovals()
    }

    func start() throws {
        let uds = MCPUDSServer(path: udsPath, core: core)
        try uds.start()
        self.uds = uds
        udsRunning = true

        guard httpEnabled else { return }
        let http = MCPHTTPServer(
            port: port,
            allowLAN: allowLAN,
            core: core,
            tokens: tokenDirectory,
            localIPs: { Set(NetScanner.interfaces().flatMap { $0.ipv4 }) })
        do {
            try http.start()
            self.http = http
            httpRunning = true
            httpError = nil
        } catch {
            httpError = error.localizedDescription
            httpRunning = false
        }
    }

    /// 停止后不可重新启动，设置变更时新建一个实例。
    func stop() {
        core.shutdown()
        http?.stop()
        http = nil
        httpRunning = false
        uds?.stop()
        uds = nil
        udsRunning = false
    }
}
