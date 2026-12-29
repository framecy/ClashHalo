import Foundation
import CryptoKit

// MARK: - Scopes

public enum MCPScope: String, CaseIterable, Codable, Sendable, Comparable {
    /// Read-only state inspection.
    case observe
    /// Active simulations / probes that do not mutate configuration.
    case simulate
    /// Configuration-changing operations (P1; not exposed by any P0 tool).
    case operate
    /// System-level operations: TUN, gateway, system proxy, kernel restart (P2).
    case privileged

    public var rank: Int {
        switch self {
        case .observe: return 0
        case .simulate: return 1
        case .operate: return 2
        case .privileged: return 3
        }
    }

    public static func < (lhs: MCPScope, rhs: MCPScope) -> Bool { lhs.rank < rhs.rank }

    public var label: String {
        switch self {
        case .observe: return "观察"
        case .simulate: return "模拟"
        case .operate: return "操作"
        case .privileged: return "特权"
        }
    }
}

// MARK: - Tokens

public struct MCPTokenRecord: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    /// SHA-256 hex of the plaintext token. The plaintext is shown once at
    /// creation and never stored.
    public let hash: String
    public let scopes: [String]
    public let createdAt: Double
    public var lastUsedAt: Double?

    public init(id: String, name: String, hash: String, scopes: [String], createdAt: Double, lastUsedAt: Double? = nil) {
        self.id = id
        self.name = name
        self.hash = hash
        self.scopes = scopes
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
    }

    public var scopeSet: Set<MCPScope> {
        Set(scopes.compactMap(MCPScope.init(rawValue:)))
    }
}

public enum MCPTokenCrypto {
    public static let prefix = "chm_"

    public static func generateToken() -> String {
        var rng = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: 0...255, using: &rng) }
        return prefix + bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8), bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    public static func verify(token: String, records: [MCPTokenRecord]) -> MCPTokenRecord? {
        guard !token.isEmpty else { return nil }
        let h = hash(token)
        for record in records where constantTimeEquals(record.hash, h) {
            return record
        }
        return nil
    }
}

/// Thread-safe token list shared between the app (writes on MainActor) and
/// the HTTP transport (reads on background connection queues).
public final class MCPTokenDirectory: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [MCPTokenRecord]

    public init(records: [MCPTokenRecord] = []) {
        self.records = records
    }

    public func replace(_ records: [MCPTokenRecord]) {
        lock.lock()
        self.records = records
        lock.unlock()
    }

    public func snapshot() -> [MCPTokenRecord] {
        lock.lock()
        defer { lock.unlock() }
        return records
    }

    public func verify(token: String) -> MCPTokenRecord? {
        let snap = snapshot()
        guard let found = MCPTokenCrypto.verify(token: token, records: snap) else { return nil }
        lock.lock()
        if let i = records.firstIndex(where: { $0.id == found.id }) {
            records[i].lastUsedAt = Date().timeIntervalSince1970
        }
        lock.unlock()
        return found
    }

    public func contains(id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return records.contains { $0.id == id }
    }

    public func scopes(forID id: String) -> Set<MCPScope>? {
        lock.lock()
        defer { lock.unlock() }
        guard let found = records.first(where: { $0.id == id }) else { return nil }
        return found.scopeSet
    }
}

// MARK: - Write policy / self-lockout

public enum MCPWritePolicy: String, Codable, Sendable, Hashable {
    /// Every write asks for confirmation in the app (default).
    case confirm
    /// Writes from a trusted (local, non-remote) session proceed without a
    /// per-call prompt. Remote sessions still get self-lockout protection.
    case trusted

    public var label: String {
        switch self {
        case .confirm: return "每次在 App 内确认"
        case .trusted: return "默认信任（常开）"
        }
    }
}

public final class MCPWritePolicyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: MCPWritePolicy

    public init(_ value: MCPWritePolicy = .confirm) {
        self.value = value
    }

    public var current: MCPWritePolicy {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    public func set(_ value: MCPWritePolicy) {
        lock.lock()
        self.value = value
        lock.unlock()
    }
}

public struct MCPPolicyDecision: Equatable, Sendable {
    public let allowed: Bool
    public let requiresApproval: Bool
    public let reason: String?

    public init(allowed: Bool, requiresApproval: Bool, reason: String?) {
        self.allowed = allowed
        self.requiresApproval = requiresApproval
        self.reason = reason
    }
}

public enum MCPPolicy {
    /// Tools that can cut the connection a remote session itself depends on.
    public static let selfLockoutRiskTools: Set<String> = [
        "set_tun", "set_system_proxy", "set_gateway", "restart_kernel", "stop_kernel", "revert_operation"
    ]

    /// True when the call would turn off TUN / gateway / system proxy, or
    /// restart/stop the kernel — i.e. it could sever a remote MCP session's
    /// own network path.
    public static func isSelfLockoutRisk(toolName: String, arguments: JSONValue) -> Bool {
        switch toolName {
        case "set_tun", "set_gateway", "set_system_proxy":
            if let on = arguments["enabled"]?.boolValue { return !on }
            if let on = arguments["on"]?.boolValue { return !on }
            return false
        case "restart_kernel", "stop_kernel", "revert_operation":
            return true
        default:
            return false
        }
    }

    /// P0 has no write tools; the decision logic is still exercised by tests
    /// and will gate P1/P2 tools without another rewrite.
    public static func evaluate(toolName: String,
                                scope: MCPScope,
                                isWrite: Bool,
                                isRemote: Bool,
                                writePolicy: MCPWritePolicy,
                                arguments: JSONValue,
                                scopes: Set<MCPScope>) -> MCPPolicyDecision {
        guard scopes.contains(scope) else {
            return MCPPolicyDecision(allowed: false, requiresApproval: false,
                                     reason: "token lacks scope \(scope.rawValue)")
        }
        guard isWrite else {
            return MCPPolicyDecision(allowed: true, requiresApproval: false, reason: nil)
        }
        if isRemote && (scope == .privileged || isSelfLockoutRisk(toolName: toolName, arguments: arguments)) {
            let reason = scope == .privileged
                ? "privileged operation from a remote session requires in-app approval"
                : "self-lockout protection: remote session must confirm in the app before cutting its own connectivity"
            return MCPPolicyDecision(allowed: true, requiresApproval: true, reason: reason)
        }
        switch writePolicy {
        case .trusted:
            return MCPPolicyDecision(allowed: true, requiresApproval: false, reason: nil)
        case .confirm:
            return MCPPolicyDecision(allowed: true, requiresApproval: true,
                                     reason: "write operation requires in-app confirmation")
        }
    }
}

// MARK: - Rate limiter

public struct MCPRateLimiter: Equatable, Sendable {
    public let capacity: Double
    public let refillPerSecond: Double
    private var tokens: Double
    private var last: Date

    public init(capacity: Double = 20, refillPerSecond: Double = 5, now: Date = Date()) {
        self.capacity = max(1, capacity)
        self.refillPerSecond = max(0, refillPerSecond)
        self.tokens = self.capacity
        self.last = now
    }

    public mutating func allow(now: Date = Date(), cost: Double = 1) -> Bool {
        let elapsed = max(0, now.timeIntervalSince(last))
        tokens = min(capacity, tokens + elapsed * refillPerSecond)
        last = now
        guard tokens >= cost else { return false }
        tokens -= cost
        return true
    }
}

// MARK: - HTTP guards (DNS rebinding / Origin)

public enum MCPHTTPGuard {
    public static func hostWithoutPort(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("[") {
            if let close = trimmed.firstIndex(of: "]") {
                return String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            }
        }
        let parts = trimmed.split(separator: ":")
        if parts.count == 2, Int(parts[1]) != nil { return String(parts[0]) }
        return trimmed
    }

    public static func isLoopbackHost(_ raw: String) -> Bool {
        let h = hostWithoutPort(raw)
        return h == "localhost" || h == "127.0.0.1" || h == "::1"
    }

    public static func isIPLiteral(_ h: String) -> Bool {
        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) && (Int($0) ?? 256) <= 255 }) {
            return true
        }
        if h.contains(":"), h.allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." }) {
            return true
        }
        return false
    }

    /// Host header must be loopback, or (when LAN access is enabled) one of
    /// our local IPs / a `.local` name / an IP literal. Requiring an IP
    /// literal or `.local` blocks DNS-rebinding via attacker-controlled names.
    public static func isAllowedHostHeader(_ hostHeader: String?, allowLAN: Bool, localIPs: Set<String>) -> Bool {
        guard let raw = hostHeader, !raw.isEmpty else { return false }
        let h = hostWithoutPort(raw)
        if h == "localhost" || h == "127.0.0.1" || h == "::1" { return true }
        guard allowLAN else { return false }
        if localIPs.contains(h) { return true }
        if h.hasSuffix(".local") { return true }
        return isIPLiteral(h)
    }

    public static func isAllowedOrigin(_ origin: String?, allowLAN: Bool) -> Bool {
        guard let origin, !origin.isEmpty else { return true }
        guard let url = URL(string: origin), let host = url.host?.lowercased() else { return false }
        if host == "localhost" || host == "127.0.0.1" || host == "::1" { return true }
        guard allowLAN else { return false }
        return isIPLiteral(host) || host.hasSuffix(".local")
    }
}

// MARK: - Redaction

public enum MCPRedaction {
    public static func redact(_ text: String) -> String {
        var s = text
        s = s.replacingOccurrences(of: "chm_[0-9a-f]{16,}", with: "chm_<redacted>", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?i)bearer\\s+[A-Za-z0-9._~+/=-]+", with: "Bearer <redacted>", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?i)(token|password|passwd|secret|apikey|api_key|auth|key)=([^&\\s\"']+)", with: "$1=<redacted>", options: .regularExpression)
        s = s.replacingOccurrences(of: "(https?://[^\\s\"'<>?]+)\\?[^\\s\"'<>]*", with: "$1?<redacted>", options: .regularExpression)
        return s
    }

    public static func redactValue(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let s): return .string(redact(s))
        case .array(let a): return .array(a.map { redactValue($0) })
        case .object(let o): return .object(o.mapValues { redactValue($0) })
        default: return value
        }
    }

    public static func redactArgs(_ args: JSONValue, maxLength: Int = 400) -> String {
        let redacted = redactValue(args).compactString()
        if redacted.count <= maxLength { return redacted }
        return String(redacted.prefix(maxLength)) + "…"
    }
}

// MARK: - Approvals & operations

public enum MCPApprovalStatus: String, Codable, Sendable {
    case pending
    case executing
    case executed
    case failed
    case denied
    case expired
}

/// User-facing view of a pending write operation awaiting in-app approval.
/// `args` is already redacted; raw arguments stay inside `MCPServerCore`.
public struct MCPApprovalView: Codable, Equatable, Sendable {
    public let id: String
    public let createdAt: String
    public let expiresAt: String
    public let tool: String
    public let toolTitle: String
    public let summary: String
    public let client: String?
    public let transport: String
    public let remote: Bool
    public let args: String
    public let privileged: Bool
    public var status: MCPApprovalStatus
    public var operationID: String?
    public var result: JSONValue?
    public var error: String?

    public init(id: String, createdAt: String, expiresAt: String, tool: String, toolTitle: String,
                summary: String, client: String?, transport: String, remote: Bool, args: String,
                privileged: Bool = false,
                status: MCPApprovalStatus, operationID: String? = nil, result: JSONValue? = nil,
                error: String? = nil) {
        self.id = id
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.tool = tool
        self.toolTitle = toolTitle
        self.summary = summary
        self.client = client
        self.transport = transport
        self.remote = remote
        self.args = args
        self.privileged = privileged
        self.status = status
        self.operationID = operationID
        self.result = result
        self.error = error
    }

    public var json: JSONValue {
        .object([
            "approval_id": .string(id),
            "status": .string(status.rawValue),
            "tool": .string(tool),
            "tool_title": .string(toolTitle),
            "summary": .string(summary),
            "client": client.map { .string($0) } ?? .null,
            "transport": .string(transport),
            "remote": .bool(remote),
            "privileged": .bool(privileged),
            "args": .string(args),
            "created_at": .string(createdAt),
            "expires_at": .string(expiresAt),
            "operation_id": operationID.map { .string($0) } ?? .null,
            "result": result ?? .null,
            "error": error.map { .string($0) } ?? .null
        ])
    }
}

public protocol MCPApprovalSink: AnyObject, Sendable {
    func requestApproval(_ approval: MCPApprovalView)
}

/// Receipt for a write tool call. Kept in memory (newest last); the audit
/// log persists the same calls on disk.
public struct MCPOperationRecord: Codable, Equatable, Sendable {
    public let id: String
    public let ts: String
    public let tool: String
    public let args: String
    public let client: String?
    public let ownerTokenID: String?
    public let transport: String
    public let remote: Bool
    public var state: String
    public var verified: JSONValue?
    public var result: JSONValue?
    public var error: String?
    public var reversible: Bool
    public var undo: JSONValue?
    public var undone: Bool
    public var undoneBy: String?

    public init(id: String, ts: String, tool: String, args: String, client: String?,
                ownerTokenID: String? = nil,
                transport: String, remote: Bool, state: String, verified: JSONValue?,
                result: JSONValue?, error: String?, reversible: Bool, undo: JSONValue?,
                undone: Bool = false, undoneBy: String? = nil) {
        self.id = id
        self.ts = ts
        self.tool = tool
        self.args = args
        self.client = client
        self.ownerTokenID = ownerTokenID
        self.transport = transport
        self.remote = remote
        self.state = state
        self.verified = verified
        self.result = result
        self.error = error
        self.reversible = reversible
        self.undo = undo
        self.undone = undone
        self.undoneBy = undoneBy
    }

    public var json: JSONValue {
        .object([
            "operation_id": .string(id),
            "ts": .string(ts),
            "tool": .string(tool),
            "args": .string(args),
            "client": client.map { .string($0) } ?? .null,
            "transport": .string(transport),
            "remote": .bool(remote),
            "state": .string(state),
            "verified": verified ?? .null,
            "result": result ?? .null,
            "error": error.map { .string($0) } ?? .null,
            "reversible": .bool(reversible),
            "undone": .bool(undone),
            "undone_by": undoneBy.map { .string($0) } ?? .null
        ])
    }
}

// MARK: - Audit

public struct MCPAuditEntry: Codable, Equatable, Sendable {
    public let ts: String
    public let session: String
    public let transport: String
    public let client: String?
    public let remote: Bool
    public let method: String
    public let tool: String?
    public let scope: String?
    public let args: String?
    public let outcome: String
    public let detail: String?
    public let durationMs: Int

    public init(ts: String = MCPAuditEntry.timestamp(), session: String, transport: String,
                client: String?, remote: Bool, method: String, tool: String?, scope: String?,
                args: String?, outcome: String, detail: String?, durationMs: Int) {
        self.ts = ts
        self.session = session
        self.transport = transport
        self.client = client
        self.remote = remote
        self.method = method
        self.tool = tool
        self.scope = scope
        self.args = args
        self.outcome = outcome
        self.detail = detail
        self.durationMs = durationMs
    }

    public static func timestamp(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

public protocol MCPAuditSink: AnyObject, Sendable {
    func record(_ entry: MCPAuditEntry)
}
