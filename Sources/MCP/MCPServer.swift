import Foundation

// MARK: - Session context

public struct MCPSessionContext: Equatable, Sendable {
    public let id: String
    /// "uds" (local stdio bridge) or "http" (remote / loopback HTTP).
    public let transport: String
    public let clientName: String?
    public let clientVersion: String?
    public let tokenID: String?
    public let clientLabel: String?
    public let scopes: Set<MCPScope>
    public let isRemote: Bool

    public init(id: String, transport: String, clientName: String? = nil, clientVersion: String? = nil,
                tokenID: String? = nil, clientLabel: String? = nil,
                scopes: Set<MCPScope>, isRemote: Bool) {
        self.id = id
        self.transport = transport
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.tokenID = tokenID
        self.clientLabel = clientLabel
        self.scopes = scopes
        self.isRemote = isRemote
    }
}

// MARK: - Server core

public actor MCPServerCore {
    private struct SessionState {
        var initialized = false
        var clientName: String?
        var clientVersion: String?
        var protocolVersion: String?
        var tokenID: String?
        var lastSeen = Date()
    }

    private struct ApprovalRecord {
        var view: MCPApprovalView
        let toolName: String
        let args: JSONValue
        let context: MCPSessionContext
        let expiresAtEpoch: Double
    }

    /// `shutdown()` 要在服务停止时同步生效，不能排在 actor 里已有的请求后面。
    private final class ShutdownFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    private static let maxOperations = 200
    static let maxPendingApprovals = 50
    static let maxPendingApprovalsPerClient = 10
    static let maxFinishedApprovals = 100
    private static let maxSessions = 512
    private static let sessionIdleTTL: TimeInterval = 3600

    private let catalog: MCPToolCatalog
    private let provider: MCPDataProvider
    private let serverInfo: MCPServerInfo
    private let instructions: String
    private let writePolicyBox: MCPWritePolicyBox
    private let tokenDirectory: MCPTokenDirectory?
    private let auditSink: MCPAuditSink?
    private let approvalSink: MCPApprovalSink?
    private let approvalTTL: TimeInterval
    private let operationsFileURL: URL?
    private var sessions: [String: SessionState] = [:]
    private var rateLimiters: [String: MCPRateLimiter] = [:]
    private var approvals: [String: ApprovalRecord] = [:]
    /// 已有结果的审批，先完成的在前。
    private var finishedApprovals: [String] = []
    /// 已过期、但还没通知界面的审批。
    private var unreportedExpirations: Set<String> = []
    private var operations: [MCPOperationRecord] = []
    private var revertingIDs: Set<String> = []
    private nonisolated let shutdownFlag = ShutdownFlag()

    public init(catalog: MCPToolCatalog, provider: MCPDataProvider, serverInfo: MCPServerInfo,
                instructions: String = MCPProtocolDefaults.instructions,
                writePolicyBox: MCPWritePolicyBox = MCPWritePolicyBox(),
                tokenDirectory: MCPTokenDirectory? = nil,
                auditSink: MCPAuditSink? = nil,
                approvalSink: MCPApprovalSink? = nil,
                approvalTTL: TimeInterval = 300,
                operationsFileURL: URL? = nil) {
        self.catalog = catalog
        self.provider = provider
        self.serverInfo = serverInfo
        self.instructions = instructions
        self.writePolicyBox = writePolicyBox
        self.tokenDirectory = tokenDirectory
        self.auditSink = auditSink
        self.approvalSink = approvalSink
        self.approvalTTL = approvalTTL > 0 ? approvalTTL : 300
        self.operationsFileURL = operationsFileURL
        self.operations = Self.loadOperations(from: operationsFileURL, cap: Self.maxOperations)
    }

    /// 服务停止后不再执行任何请求或审批。已经开始执行的操作会做完并留下记录。
    public nonisolated func shutdown() { shutdownFlag.set() }

    /// Handles one newline-delimited JSON-RPC message (or a batch array).
    /// Returns the response line (without trailing newline), or nil when the
    /// input was a notification / produced no response.
    public func handle(_ line: String, context: MCPSessionContext) async -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        let value: JSONValue
        do {
            value = try JSONValue.decode(data)
        } catch {
            return JSONRPC.failure(id: nil, code: JSONRPCErrorCode.parseError, message: "parse error").compactString()
        }
        if case .array(let items) = value {
            var responses: [JSONValue] = []
            for item in items {
                if let response = await handleValue(item, context: context) {
                    responses.append(response)
                }
            }
            if responses.isEmpty { return nil }
            if responses.count == 1 { return responses[0].compactString() }
            return JSONValue.array(responses).compactString()
        }
        return (await handleValue(value, context: context))?.compactString()
    }

    private func handleValue(_ value: JSONValue, context: MCPSessionContext) async -> JSONValue? {
        switch JSONRPC.parseObject(value) {
        case .invalid(let id, let message):
            return JSONRPC.failure(id: id, code: JSONRPCErrorCode.invalidRequest, message: message)
        case .request(let request):
            guard !shutdownFlag.isSet else {
                return request.id.map {
                    JSONRPC.failure(id: $0, code: JSONRPCErrorCode.serverError, message: "server stopped")
                }
            }
            if sessions[context.id] == nil, sessions.count >= Self.maxSessions {
                pruneIdleSessions()
                if sessions.count >= Self.maxSessions {
                    let fallback = sessions.min { $0.value.lastSeen < $1.value.lastSeen }?.key
                    if let fallback { sessions.removeValue(forKey: fallback) }
                }
                let live = Set(sessions.keys).union(sessions.values.compactMap(\.tokenID))
                rateLimiters = rateLimiters.filter { live.contains($0.key) }
            }
            var state = sessions[context.id] ?? SessionState()
            if let bound = state.tokenID, let current = context.tokenID, bound != current {
                return JSONRPC.failure(id: request.id ?? .null, code: JSONRPCErrorCode.forbidden,
                                       message: "session belongs to a different token")
            }
            state.tokenID = state.tokenID ?? context.tokenID
            state.lastSeen = Date()
            defer { sessions[context.id] = state }

            if request.method == "initialize" {
                let negotiated = MCPProtocolVersion.negotiate(client: request.params?["protocolVersion"]?.stringValue)
                state.initialized = true
                state.clientName = request.params?["clientInfo"]?["name"]?.stringValue
                state.clientVersion = request.params?["clientInfo"]?["version"]?.stringValue
                state.protocolVersion = negotiated
                let result: JSONValue = .object([
                    "protocolVersion": .string(negotiated),
                    "capabilities": .object([
                        "tools": .object(["listChanged": .bool(false)]),
                        "resources": .object(["subscribe": .bool(false), "listChanged": .bool(false)]),
                        "prompts": .object(["listChanged": .bool(false)])
                    ]),
                    "serverInfo": .object([
                        "name": .string(serverInfo.name),
                        "version": .string(serverInfo.version)
                    ]),
                    "instructions": .string(instructions)
                ])
                guard let id = request.id else { return nil }
                return JSONRPC.success(id: id, result: result)
            }

            // Notifications never receive a response.
            guard let id = request.id else { return nil }

            switch request.method {
            case "ping":
                return JSONRPC.success(id: id, result: .object([:]))

            case "tools/list":
                guard state.initialized else { return notInitialized(id) }
                let list = catalog.tools
                    .filter { context.scopes.contains($0.definition.scope) }
                    .map { $0.definition.json }
                return JSONRPC.success(id: id, result: .object(["tools": .array(list)]))

            case "tools/call":
                guard state.initialized else { return notInitialized(id) }
                return await handleToolCall(id: id, params: request.params ?? .object([:]), context: context)

            case "resources/list":
                guard state.initialized else { return notInitialized(id) }
                let list = context.scopes.contains(.observe) ? Self.resourceList : []
                return JSONRPC.success(id: id, result: .object(["resources": .array(list)]))

            case "resources/read":
                guard state.initialized else { return notInitialized(id) }
                return await handleResourceRead(id: id, params: request.params ?? .object([:]), context: context)

            case "prompts/list":
                guard state.initialized else { return notInitialized(id) }
                return JSONRPC.success(id: id, result: .object(["prompts": .array(Self.promptList)]))

            case "prompts/get":
                guard state.initialized else { return notInitialized(id) }
                return handlePromptGet(id: id, params: request.params ?? .object([:]))

            case "logging/setLevel":
                return JSONRPC.success(id: id, result: .object([:]))

            default:
                return JSONRPC.failure(id: id, code: JSONRPCErrorCode.methodNotFound, message: "method not found: \(request.method)")
            }
        }
    }

    private func notInitialized(_ id: JSONValue) -> JSONValue {
        JSONRPC.failure(id: id, code: JSONRPCErrorCode.notInitialized, message: "server not initialized")
    }

    private func pruneIdleSessions(now: Date = Date()) {
        sessions = sessions.filter { now.timeIntervalSince($0.value.lastSeen) < Self.sessionIdleTTL }
    }

    private func effectiveScopes(for context: MCPSessionContext) -> Set<MCPScope> {
        // If a token directory is attached and the token was revoked, fail closed.
        guard context.transport != "uds", let tokenDirectory, let tokenID = context.tokenID else {
            return context.scopes
        }
        return tokenDirectory.scopes(forID: tokenID) ?? []
    }

    private func isOwnerOrPrivileged(_ context: MCPSessionContext, ownerTokenID: String?) -> Bool {
        // stdio (uds) is a single trusted local user; HTTP tokens are isolated by
        // tokenID for operations created in this session, while operations
        // persisted from older versions (ownerTokenID == nil) remain visible.
        guard context.transport != "uds", let tokenID = context.tokenID else { return true }
        guard let ownerTokenID else { return true }
        return ownerTokenID == tokenID
    }

    // MARK: Tools

    /// 按令牌限流：同一个令牌多开几个会话不能换来更多额度。
    private func allowCall(from context: MCPSessionContext) -> Bool {
        rateLimiters[context.tokenID ?? context.id, default: MCPRateLimiter()].allow()
    }

    private func handleToolCall(id: JSONValue, params: JSONValue, context: MCPSessionContext) async -> JSONValue {
        guard let name = params["name"]?.stringValue, !name.isEmpty else {
            return JSONRPC.failure(id: id, code: JSONRPCErrorCode.invalidParams, message: "missing tool name")
        }
        let args = params["arguments"] ?? .object([:])
        guard let tool = catalog.byName[name] else {
            return JSONRPC.failure(id: id, code: JSONRPCErrorCode.invalidParams, message: "unknown tool: \(name)")
        }
        let definition = tool.definition
        // 必须在创建审批之前：需要确认的请求同样会占用内存并弹到用户面前。
        guard allowCall(from: context) else {
            return rejectOverload(id: id, definition: definition, args: args, context: context,
                                  message: "rate limited")
        }
        let decision = MCPPolicy.evaluate(
            toolName: name,
            scope: definition.scope,
            isWrite: !definition.annotations.readOnlyHint,
            isRemote: context.isRemote,
            writePolicy: writePolicyBox.current,
            arguments: args,
            scopes: context.scopes)
        let effective = effectiveScopes(for: context)
        if effective.isEmpty && context.transport != "uds" {
            emitAudit(context: context, method: "tools/call", tool: name, scope: definition.scope.rawValue,
                      args: MCPRedaction.redactArgs(args), outcome: "denied", detail: "token revoked", durationMs: 0)
            return JSONRPC.failure(id: id, code: JSONRPCErrorCode.forbidden,
                                   message: "访问令牌已被撤销")
        }
        if !decision.allowed {
            emitAudit(context: context, method: "tools/call", tool: name, scope: definition.scope.rawValue,
                      args: MCPRedaction.redactArgs(args), outcome: "denied", detail: decision.reason, durationMs: 0)
            return JSONRPC.failure(id: id, code: JSONRPCErrorCode.forbidden,
                                   message: decision.reason ?? "forbidden")
        }
        if decision.requiresApproval {
            pruneExpiredApprovals()
            let pending = approvals.values.filter { $0.view.status == .pending }
            let mine = pending.filter { ($0.context.tokenID ?? $0.context.id) == (context.tokenID ?? context.id) }
            guard pending.count < Self.maxPendingApprovals, mine.count < Self.maxPendingApprovalsPerClient else {
                return rejectOverload(id: id, definition: definition, args: args, context: context,
                                      message: "待确认的请求过多，请等用户在 ClashHalo 内处理后再提交")
            }
            let approval = makeApproval(tool: definition, args: args, context: context, reason: decision.reason)
            approvals[approval.view.id] = approval
            approvalSink?.requestApproval(approval.view)
            emitAudit(context: context, method: "tools/call", tool: name, scope: definition.scope.rawValue,
                      args: MCPRedaction.redactArgs(args), outcome: "approval_required",
                      detail: approval.view.summary, durationMs: 0)
            return JSONRPC.failure(
                id: id,
                code: JSONRPCErrorCode.approvalRequired,
                message: decision.reason ?? "approval required",
                data: .object([
                    "approval_id": .string(approval.view.id),
                    "status": .string("pending"),
                    "tool": .string(approval.view.tool),
                    "summary": .string(approval.view.summary),
                    "expires_at": .string(approval.view.expiresAt)
                ]))
        }
        return await executeToolCall(id: id, tool: tool, args: args, context: context)
    }

    private func rejectOverload(id: JSONValue, definition: MCPToolDefinition, args: JSONValue,
                                context: MCPSessionContext, message: String) -> JSONValue {
        emitAudit(context: context, method: "tools/call", tool: definition.name, scope: definition.scope.rawValue,
                  args: MCPRedaction.redactArgs(args), outcome: "rate_limited", detail: message, durationMs: 0)
        return JSONRPC.failure(id: id, code: JSONRPCErrorCode.serverError, message: message)
    }

    private func executeToolCall(id: JSONValue, tool: MCPTool, args: JSONValue,
                                 context: MCPSessionContext) async -> JSONValue {
        let name = tool.definition.name
        let started = Date()
        let result: MCPToolResult
        let scopes = effectiveScopes(for: context)
        if scopes.isEmpty {
            result = .error("访问令牌已失效或被撤销")
        } else if !scopes.contains(tool.definition.scope) {
            result = .error("token lacks scope \(tool.definition.scope.rawValue)")
        } else if name == "get_operation" || name == "list_operations" || name == "get_approval" {
            result = handleMetaTool(name: name, args: args, context: context)
        } else if name == "revert_operation" {
            result = await executeRevert(args: args, context: context, scopes: scopes)
        } else if tool.definition.annotations.readOnlyHint {
            result = await tool.handler(args, provider)
        } else {
            let raw = await tool.handler(args, provider)
            if raw.isError && raw.structured == nil {
                // Input validation error: no operation record is created.
                result = raw
            } else {
                let receipt = recordWrite(toolName: name, args: args, rawResult: raw, context: context)
                result = receipt
            }
        }
        let durationMs = Int(Date().timeIntervalSince(started) * 1000)
        emitAudit(context: context, method: "tools/call", tool: name, scope: tool.definition.scope.rawValue,
                  args: MCPRedaction.redactArgs(args),
                  outcome: result.isError ? "error" : "ok",
                  detail: result.isError ? result.text : nil,
                  durationMs: durationMs)
        return JSONRPC.success(id: id, result: result.json)
    }

    // MARK: Write receipts

    private static func randomID(_ prefix: String) -> String {
        prefix + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12)
    }

    /// Wraps a write tool's payload into a receipt and stores the operation.
    /// The provider payload convention is:
    /// `{ state, verified, result, error?, undo? }`.
    private func recordWrite(toolName: String, args: JSONValue, rawResult: MCPToolResult,
                             context: MCPSessionContext, reversibleOverride: Bool? = nil) -> MCPToolResult {
        let payload = rawResult.structured?.objectValue
        let state = payload?["state"]?.stringValue ?? (rawResult.isError ? "failed" : "applied")
        let verified = payload?["verified"]
        let resultPayload: JSONValue? = payload?["result"] ?? rawResult.structured ?? (rawResult.isError ? nil : .string(rawResult.text))
        let undo = payload?["undo"]
        let reversible = reversibleOverride ?? (state == "applied" && undo != nil && !(undo?.isNull ?? true))
        let error: String?
        if state == "failed" {
            error = payload?["error"]?.stringValue ?? rawResult.text
        } else {
            error = nil
        }
        let record = MCPOperationRecord(
            id: Self.randomID("op_"),
            ts: MCPAuditEntry.timestamp(),
            tool: toolName,
            args: MCPRedaction.redactArgs(args),
            client: context.clientLabel ?? context.tokenID,
            ownerTokenID: context.transport == "uds" ? nil : context.tokenID,
            transport: context.transport,
            remote: context.isRemote,
            state: state,
            verified: verified,
            result: resultPayload,
            error: error,
            reversible: reversible,
            undo: reversible ? undo : nil)
        operations.append(record)
        if operations.count > Self.maxOperations {
            operations.removeFirst(operations.count - Self.maxOperations)
        }
        persistOperations()
        var receipt: [String: JSONValue] = [
            "operation_id": .string(record.id),
            "state": .string(state),
            "verified": verified ?? .null,
            "result": resultPayload ?? .null,
            "reversible": .bool(reversible),
            "error": error.map { .string($0) } ?? .null
        ]
        if reversible { receipt["undo_tool"] = .string("revert_operation") }
        let receiptValue = JSONValue.object(receipt)
        return MCPToolResult(text: receiptValue.compactString(), structured: receiptValue,
                             isError: state == "failed" || (rawResult.isError && payload == nil))
    }

    private static func requiredScope(ofTool toolName: String) -> MCPScope {
        MCPPolicy.selfLockoutRiskTools.contains(toolName) ? .privileged : .operate
    }

    private func executeRevert(args: JSONValue, context: MCPSessionContext, scopes: Set<MCPScope>) async -> MCPToolResult {
        guard let operationID = args["operation_id"]?.stringValue, !operationID.isEmpty else {
            return .error("缺少参数：operation_id")
        }
        guard let original = operations.first(where: { $0.id == operationID }) else {
            return .error("未找到操作记录：\(operationID)")
        }
        guard original.reversible, let undo = original.undo else {
            return .error("该操作不可撤销：\(operationID)")
        }
        guard !original.undone else {
            return .error("该操作已撤销（由 \(original.undoneBy ?? "-")）")
        }
        guard revertingIDs.insert(operationID).inserted else {
            return .error("该操作正在撤销中：\(operationID)")
        }
        defer { revertingIDs.remove(operationID) }
        guard isOwnerOrPrivileged(context, ownerTokenID: original.ownerTokenID) else {
            return .error("只能撤销由当前令牌执行的操作")
        }
        let origScope = catalog.byName[original.tool]?.definition.scope
            ?? Self.requiredScope(ofTool: original.tool)
        guard scopes.contains(origScope) else {
            return .error("撤销该操作需要 \(origScope.rawValue) 权限")
        }
        let payload = await provider.performUndo(undo)
        let raw = MCPToolResult.ok(payload)
        let receipt = recordWrite(
            toolName: "revert_operation",
            args: .object(["operation_id": .string(operationID), "undo_kind": original.undo?["kind"] ?? .string(original.tool)]),
            rawResult: raw,
            context: context,
            reversibleOverride: false)
        let newState = receipt.structured?["state"]?.stringValue ?? "failed"
        if newState == "applied" || newState == "noop" {
            let newID = receipt.structured?["operation_id"]?.stringValue ?? ""
            // 重新按 id 查找：等待期间以及上面的 recordWrite 都可能让下标移位。
            if let index = operations.firstIndex(where: { $0.id == operationID }) {
                operations[index].undone = true
                operations[index].undoneBy = newID
                persistOperations()
            }
        }
        return receipt
    }

    private func handleMetaTool(name: String, args: JSONValue, context: MCPSessionContext) -> MCPToolResult {
        switch name {
        case "get_operation":
            guard let operationID = args["operation_id"]?.stringValue, !operationID.isEmpty else {
                return .error("缺少参数：operation_id")
            }
            guard let record = operations.first(where: {
                $0.id == operationID && isOwnerOrPrivileged(context, ownerTokenID: $0.ownerTokenID)
            }) else {
                return .error("未找到操作记录：\(operationID)")
            }
            return .ok(record.json)
        case "list_operations":
            let limit = max(1, min(args["limit"]?.intValue ?? 20, 100))
            let visible = operations.filter { isOwnerOrPrivileged(context, ownerTokenID: $0.ownerTokenID) }
            let items = Array(visible.reversed().prefix(limit)).map { $0.json }
            return .ok(.object(["total": .int(Int64(visible.count)), "operations": .array(items)]))
        case "get_approval":
            guard let approvalID = args["approval_id"]?.stringValue, !approvalID.isEmpty else {
                return .error("缺少参数：approval_id")
            }
            pruneExpiredApprovals()
            guard let record = approvals[approvalID],
                  isOwnerOrPrivileged(context, ownerTokenID: record.context.transport == "uds" ? nil : record.context.tokenID) else {
                return .error("未找到审批请求：\(approvalID)")
            }
            return .ok(record.view.json)
        default:
            return .error("unknown meta tool: \(name)")
        }
    }

    // MARK: Approvals

    private func makeApproval(tool: MCPToolDefinition, args: JSONValue, context: MCPSessionContext,
                              reason: String?) -> ApprovalRecord {
        let now = Date()
        let expires = now.addingTimeInterval(approvalTTL)
        let summary = Self.describeWrite(toolName: tool.name, args: args)
        let view = MCPApprovalView(
            id: Self.randomID("ap_"),
            createdAt: MCPAuditEntry.timestamp(now),
            expiresAt: MCPAuditEntry.timestamp(expires),
            tool: tool.name,
            toolTitle: tool.title,
            summary: summary,
            client: context.clientLabel ?? context.tokenID,
            transport: context.transport,
            remote: context.isRemote,
            args: MCPRedaction.redactArgs(args),
            privileged: tool.scope == .privileged,
            status: .pending)
        return ApprovalRecord(view: view, toolName: tool.name, args: args, context: context,
                              expiresAtEpoch: expires.timeIntervalSince1970)
    }

    private func updateApproval(_ id: String, view: MCPApprovalView) {
        guard approvals[id] != nil else { return }
        approvals[id]?.view = view
        guard view.status != .pending, view.status != .executing else { return }
        finishedApprovals.append(id)
        while finishedApprovals.count > Self.maxFinishedApprovals {
            approvals.removeValue(forKey: finishedApprovals.removeFirst())
        }
    }

    private func pruneExpiredApprovals(now: Date = Date()) {
        let expired = approvals.filter {
            $0.value.view.status == .pending && now.timeIntervalSince1970 > $0.value.expiresAtEpoch
        }
        for (id, record) in expired.sorted(by: { $0.value.expiresAtEpoch < $1.value.expiresAtEpoch }) {
            var view = record.view
            view.status = .expired
            unreportedExpirations.insert(id)
            updateApproval(id, view: view)
        }
    }

    /// 供界面定时调用。返回上次调用以来过期的审批，包括由其他请求顺带清理掉的。
    public func expireStaleApprovals() -> Set<String> {
        pruneExpiredApprovals()
        defer { unreportedExpirations.removeAll() }
        return unreportedExpirations
    }

    private static func loadOperations(from url: URL?, cap: Int) -> [MCPOperationRecord] {
        guard let url, let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([MCPOperationRecord].self, from: data) else {
            return []
        }
        return Array(list.suffix(cap))
    }

    private func persistOperations() {
        guard let url = operationsFileURL else { return }
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent().path
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        do {
            let data = try JSONEncoder().encode(operations)
            try data.write(to: url, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            // Never fail a completed system change because receipt persistence failed.
        }
    }

    /// Called by the app when the user approves or denies a pending request.
    /// Approval executes the stored tool call exactly once and records a
    /// normal operation receipt.
    public func resolveApproval(id: String, approved: Bool) async -> MCPApprovalView? {
        guard !shutdownFlag.isSet else { return nil }
        pruneExpiredApprovals()
        unreportedExpirations.remove(id)
        guard let record = approvals[id] else { return nil }
        guard record.view.status == .pending else { return record.view }

        if !approved {
            var view = record.view
            view.status = .denied
            updateApproval(id, view: view)
            let scope = catalog.byName[record.toolName]?.definition.scope.rawValue ?? MCPScope.operate.rawValue
            emitAudit(context: record.context, method: "approvals/resolve", tool: record.toolName,
                      scope: scope, args: MCPRedaction.redactArgs(record.args),
                      outcome: "denied", detail: record.view.summary, durationMs: 0)
            return view
        }

        guard let currentTool = catalog.byName[record.toolName] else {
            var view = record.view
            view.status = .failed
            view.error = "工具已不存在：\(record.toolName)"
            updateApproval(id, view: view)
            return view
        }

        // Re-verify the token's CURRENT scopes and write policy right before
        // executing. A token revoked or narrowed while the approval was pending
        // must never be allowed to run with its old privileges.
        let currentScopes = effectiveScopes(for: record.context)
        guard currentScopes.contains(currentTool.definition.scope) else {
            var view = record.view
            view.status = .denied
            view.error = "令牌已被撤销或不再具备 \(currentTool.definition.scope.rawValue) 权限"
            updateApproval(id, view: view)
            emitAudit(context: record.context, method: "approvals/resolve", tool: record.toolName,
                      scope: currentTool.definition.scope.rawValue, args: MCPRedaction.redactArgs(record.args),
                      outcome: "denied", detail: view.error, durationMs: 0)
            return view
        }

        // Mark executing BEFORE awaiting: a concurrent resolveApproval (double
        // click / retry) sees non-pending and returns immediately instead of
        // running the side-effecting tool twice.
        var executingView = record.view
        executingView.status = .executing
        updateApproval(id, view: executingView)

        guard let tool = catalog.byName[record.toolName] else {
            return executingView
        }

        let response = await executeToolCall(
            id: .string("approval"),
            tool: tool,
            args: record.args,
            context: record.context)
        let result = response["result"]
        let isError = result?["isError"]?.boolValue ?? false
        let structured = result?["structuredContent"]
        let state = structured?["state"]?.stringValue

        var view = record.view
        if isError || state == "failed" {
            view.status = .failed
            view.error = result?["content"]?[0]?["text"]?.stringValue ?? "执行失败"
        } else {
            view.status = .executed
        }
        view.operationID = structured?["operation_id"]?.stringValue
        view.result = structured
        updateApproval(id, view: view)
        emitAudit(context: record.context, method: "approvals/resolve", tool: record.toolName,
                  scope: tool.definition.scope.rawValue, args: MCPRedaction.redactArgs(record.args),
                  outcome: view.status == .executed ? "executed" : "failed",
                  detail: view.error ?? record.view.summary, durationMs: 0)
        return view
    }

    static func describeWrite(toolName: String, args: JSONValue) -> String {
        switch toolName {
        case "select_proxy":
            return "切换节点：策略组「\(args["group"]?.stringValue ?? "?")」→「\(args["name"]?.stringValue ?? "?")」"
        case "switch_profile":
            return "切换配置：\(args["profile_id"]?.stringValue ?? "?")"
        case "set_mode":
            return "切换代理模式：\(args["mode"]?.stringValue ?? "?")"
        case "refresh_subscription":
            return "刷新订阅：\(args["name"]?.stringValue ?? "全部")"
        case "close_connections":
            if args["all"]?.boolValue == true { return "断开全部活动连接" }
            if let host = args["host"]?.stringValue { return "断开主机 \(host) 的活动连接" }
            if let id = args["id"]?.stringValue { return "断开连接 \(id)" }
            return "断开活动连接"
        case "set_system_proxy":
            return args["enabled"]?.boolValue == true ? "开启系统代理" : "关闭系统代理"
        case "apply_rule_change":
            let verb = args["action"]?.stringValue == "remove" ? "删除" : "添加"
            return "\(verb)规则：\(args["rule"]?.stringValue ?? "?")"
        case "revert_operation":
            return "撤销操作：\(args["operation_id"]?.stringValue ?? "?")"
        case "set_tun":
            return args["enabled"]?.boolValue == true ? "开启 TUN 模式" : "关闭 TUN 模式"
        case "set_gateway":
            return args["enabled"]?.boolValue == true ? "开启网关中枢（旁路由）" : "关闭网关中枢（旁路由）"
        case "restart_kernel":
            return "重启 mihomo 内核"
        case "heal_zombie_tun":
            return "执行僵尸 TUN 自愈"
        case "adopt_direct_exclusion":
            let cidrs = args["cidrs"]?.arrayValue?.compactMap { $0.stringValue } ?? []
            return "采纳直连网段排除：\(cidrs.joined(separator: "、"))"
        case "run_self_heal":
            return "运行自愈巡检（僵尸 TUN / TUN 数据面 / 网关声明）"
        default:
            return "\(toolName) \(MCPRedaction.redactArgs(args, maxLength: 160))"
        }
    }

    // MARK: Resources

    private static let resourceList: [JSONValue] = [
        .object([
            "uri": .string("clashhalo://status"), "name": .string("status"),
            "description": .string("当前状态快照（与 get_status 相同）"),
            "mimeType": .string("application/json")
        ]),
        .object([
            "uri": .string("clashhalo://health"), "name": .string("health"),
            "description": .string("健康体检（与 get_health_report 相同）"),
            "mimeType": .string("application/json")
        ]),
        .object([
            "uri": .string("clashhalo://profiles"), "name": .string("profiles"),
            "description": .string("本地配置列表（不含订阅 URL）"),
            "mimeType": .string("application/json")
        ]),
        .object([
            "uri": .string("clashhalo://agent-guide"), "name": .string("agent-guide"),
            "description": .string("给 AI 代理的使用说明与边界"),
            "mimeType": .string("text/markdown")
        ])
    ]

    private func handleResourceRead(id: JSONValue, params: JSONValue, context: MCPSessionContext) async -> JSONValue {
        guard let uri = params["uri"]?.stringValue, !uri.isEmpty else {
            return JSONRPC.failure(id: id, code: JSONRPCErrorCode.invalidParams, message: "missing uri")
        }
        guard effectiveScopes(for: context).contains(.observe) else {
            emitAudit(context: context, method: "resources/read", tool: nil, scope: MCPScope.observe.rawValue,
                      args: MCPRedaction.redactArgs(params), outcome: "denied", detail: "missing scope observe", durationMs: 0)
            return JSONRPC.failure(id: id, code: JSONRPCErrorCode.forbidden, message: "token lacks scope observe")
        }
        let text: String
        let mime: String
        switch uri {
        case "clashhalo://status":
            text = (await provider.status()).compactString()
            mime = "application/json"
        case "clashhalo://health":
            text = (await provider.healthReport()).compactString()
            mime = "application/json"
        case "clashhalo://profiles":
            text = (await provider.listProfiles()).compactString()
            mime = "application/json"
        case "clashhalo://agent-guide":
            text = await provider.agentGuide()
            mime = "text/markdown"
        default:
            return JSONRPC.failure(id: id, code: JSONRPCErrorCode.invalidParams, message: "unknown resource: \(uri)")
        }
        emitAudit(context: context, method: "resources/read", tool: nil, scope: MCPScope.observe.rawValue,
                  args: MCPRedaction.redactArgs(params), outcome: "ok", detail: nil, durationMs: 0)
        return JSONRPC.success(id: id, result: .object([
            "contents": .array([
                .object(["uri": .string(uri), "mimeType": .string(mime), "text": .string(text)])
            ])
        ]))
    }

    // MARK: Prompts

    private static let promptList: [JSONValue] = [
        .object([
            "name": .string("diagnose_no_internet"),
            "description": .string("排查本机无法上网：先体检，再查 DNS 账本、规则匹配、连接与日志，按证据汇报。"),
            "arguments": .array([])
        ]),
        .object([
            "name": .string("why_blocked"),
            "description": .string("解释某个域名为什么被拦截或走错线路：模拟规则匹配 + 解释连接。"),
            "arguments": .array([
                .object(["name": .string("host"), "description": .string("要排查的域名"), "required": .bool(true)])
            ])
        ])
    ]

    private func handlePromptGet(id: JSONValue, params: JSONValue) -> JSONValue {
        guard let name = params["name"]?.stringValue else {
            return JSONRPC.failure(id: id, code: JSONRPCErrorCode.invalidParams, message: "missing prompt name")
        }
        let arguments = params["arguments"] ?? .object([:])
        let text: String
        switch name {
        case "diagnose_no_internet":
            text = """
            请按以下顺序诊断本机无法上网的原因，每一步都引用工具返回的证据，不要猜测：
            1. 调用 get_health_report 与 get_status，确认内核可达性、TUN/系统代理/网关状态、内存。
            2. 调用 get_dns_state 检查系统 DNS 重定向账本是否残留或 pending。
            3. 用 dns_query 查询一个常见域名，确认解析是否正常。
            4. 调用 list_connections 与 explain_connection 查看活动连接的规则与链路。
            5. 必要时 tail_logs 查看最近日志（已脱敏）。
            写操作可能返回 -32010（需要用户在 ClashHalo 内批准）：把 approval_id 与摘要转告用户，等待批准后用 get_approval 查询结果；不要重复提交同一写操作。
            """
        case "why_blocked":
            let host = arguments["host"]?.stringValue ?? "<host>"
            text = """
            请解释域名 \(host) 为什么被拦截或走了当前线路：
            1. 调用 simulate_rule_match（host=\(host)）查看首个命中的规则；注意返回的 skipped_types 表示未判定的规则类型。
            2. 调用 list_connections（host=\(host)）与 explain_connection 查看是否有活动连接及其规则/链路。
            3. 如涉及 DNS，调用 dns_query（name=\(host)）。
            汇报时区分「模拟结果」与「内核真实观测」，并给出证据字段。
            """
        default:
            return JSONRPC.failure(id: id, code: JSONRPCErrorCode.invalidParams, message: "unknown prompt: \(name)")
        }
        return JSONRPC.success(id: id, result: .object([
            "description": .string(name),
            "messages": .array([
                .object([
                    "role": .string("user"),
                    "content": .object(["type": .string("text"), "text": .string(text)])
                ])
            ])
        ]))
    }

    // MARK: Audit

    private func emitAudit(context: MCPSessionContext, method: String, tool: String?, scope: String?,
                           args: String?, outcome: String, detail: String?, durationMs: Int) {
        guard let auditSink else { return }
        let entry = MCPAuditEntry(
            session: context.id,
            transport: context.transport,
            client: context.clientLabel ?? context.tokenID,
            remote: context.isRemote,
            method: method,
            tool: tool,
            scope: scope,
            args: args,
            outcome: outcome,
            detail: detail.map { MCPRedaction.redact($0) },
            durationMs: durationMs)
        auditSink.record(entry)
    }
}
