import Foundation

/// Portable backup for profiles, the running config and a small set of UI
/// preferences. Versioned so a future restore can migrate old files.
public struct BackupBundle: Codable, Equatable {
    public static let currentSchema = 1
    public let schemaVersion: Int
    public let createdAt: Date
    public let appVersion: String
    public let profiles: [BackupProfile]
    public let activeProfileID: String
    public let runningConfig: String?
    public let preferences: [String: String]
    /// Reserved for the merge/script override layer added in Phase 3.
    public let overrides: [String: String]?

    public init(schemaVersion: Int = BackupBundle.currentSchema,
                createdAt: Date = Date(), appVersion: String,
                profiles: [BackupProfile], activeProfileID: String,
                runningConfig: String?, preferences: [String: String],
                overrides: [String: String]? = nil) {
        self.schemaVersion = schemaVersion
        self.createdAt = createdAt
        self.appVersion = appVersion
        self.profiles = profiles
        self.activeProfileID = activeProfileID
        self.runningConfig = runningConfig
        self.preferences = preferences
        self.overrides = overrides
    }
}

public struct BackupProfile: Codable, Equatable {
    public let id: String
    public let name: String
    public let source: String
    public let url: String?
    public let importedAt: Date
    public let updatedAt: Date
    public let isApplied: Bool?
    public let appliedHash: String?
    public let content: String

    public init(id: String, name: String, source: String, url: String?,
                importedAt: Date, updatedAt: Date, isApplied: Bool?,
                appliedHash: String?, content: String) {
        self.id = id; self.name = name; self.source = source; self.url = url
        self.importedAt = importedAt; self.updatedAt = updatedAt
        self.isApplied = isApplied; self.appliedHash = appliedHash; self.content = content
    }
}

public struct BackupPreview: Equatable {
    public let createdAt: Date
    public let appVersion: String
    public let profileCount: Int
    public let runningConfigBytes: Int
    public let preferenceCount: Int
    public let activeProfileName: String?
    public let hasOverrides: Bool

    public init(createdAt: Date, appVersion: String, profileCount: Int,
                runningConfigBytes: Int, preferenceCount: Int,
                activeProfileName: String?, hasOverrides: Bool) {
        self.createdAt = createdAt; self.appVersion = appVersion
        self.profileCount = profileCount; self.runningConfigBytes = runningConfigBytes
        self.preferenceCount = preferenceCount; self.activeProfileName = activeProfileName
        self.hasOverrides = hasOverrides
    }
}

public enum BackupError: LocalizedError, Equatable {
    case unsupportedSchema(Int)
    case invalidProfileID
    case encodeFailed
    case decodeFailed
    case webDAVNotConfigured
    case http(Int)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let v): return "不支持的备份版本：\(v)"
        case .invalidProfileID: return "备份内的配置标识无效或重复"
        case .encodeFailed: return "备份编码失败"
        case .decodeFailed: return "备份文件无法解析"
        case .webDAVNotConfigured: return "WebDAV 地址、用户名或密码不完整"
        case .http(let code): return "WebDAV 返回 HTTP \(code)"
        }
    }
}

public enum BackupService {
    public static let fileExtension = "clashhalo-backup.json"

    /// UI preferences that are safe and useful to carry across devices. Kernel
    /// secrets and subscription URLs are deliberately not in this list.
    public static let preferenceKeys = [
        "trafficRefreshInterval", "menuBarGroups", "showDock",
        "proxies.displayMode", "proxies.closeOnSwitch", "rules.groupByType",
        "kernel.channel", "ui.language"
    ]

    /// 备份文件可能来自网盘或他人，只恢复本应用会导出的偏好，
    /// 不能借此改写 MCP 权限、内核地址等其他设置。
    public static func restorablePreferences(of bundle: BackupBundle) -> [String: String] {
        bundle.preferences.filter { preferenceKeys.contains($0.key) }
    }

    /// 配置标识会直接拼进文件路径，含 `/` 或 `..` 时能写到配置目录之外。
    public static func hasSafeProfileIDs(_ bundle: BackupBundle) -> Bool {
        let ids = bundle.profiles.map(\.id)
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        return Set(ids).count == ids.count
            && ids.allSatisfy { !$0.isEmpty && $0.count <= 128 && $0.allSatisfy(allowed.contains) }
    }

    public static func preview(of bundle: BackupBundle) -> BackupPreview {
        BackupPreview(
            createdAt: bundle.createdAt,
            appVersion: bundle.appVersion,
            profileCount: bundle.profiles.count,
            runningConfigBytes: bundle.runningConfig?.utf8.count ?? 0,
            preferenceCount: restorablePreferences(of: bundle).count,
            activeProfileName: bundle.profiles.first(where: { $0.id == bundle.activeProfileID })?.name,
            hasOverrides: !(bundle.overrides ?? [:]).isEmpty
        )
    }

    public static func encode(_ bundle: BackupBundle) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do { return try encoder.encode(bundle) } catch { throw BackupError.encodeFailed }
    }

    public static func decode(_ data: Data) throws -> BackupBundle {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let bundle = try? decoder.decode(BackupBundle.self, from: data) else {
            throw BackupError.decodeFailed
        }
        guard bundle.schemaVersion <= BackupBundle.currentSchema else {
            throw BackupError.unsupportedSchema(bundle.schemaVersion)
        }
        guard hasSafeProfileIDs(bundle) else { throw BackupError.invalidProfileID }
        return bundle
    }

    public static func write(_ bundle: BackupBundle, to url: URL) throws {
        try encode(bundle).write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static func read(from url: URL) throws -> BackupBundle {
        guard let data = try? Data(contentsOf: url) else { throw BackupError.decodeFailed }
        return try decode(data)
    }

    public static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return base.appendingPathComponent("ClashHalo/backups", isDirectory: true)
    }

    public static func writeAutoBackup(_ bundle: BackupBundle) throws -> URL {
        let dir = defaultDirectory()
        try FileManager.default.createDirectory(atPath: dir.path, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = dir.appendingPathComponent("backup-\(formatter.string(from: bundle.createdAt)).json")
        try write(bundle, to: url)
        pruneAutoBackups(in: dir, keeping: 10)
        return url
    }

    public static func listAutoBackups() -> [URL] {
        let dir = defaultDirectory()
        guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return items.filter { $0.lastPathComponent.hasPrefix("backup-") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private static func pruneAutoBackups(in dir: URL, keeping: Int) {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let backups = files.filter { $0.lastPathComponent.hasPrefix("backup-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in backups.dropFirst(keeping) { try? FileManager.default.removeItem(at: old) }
    }

    public static func webDAVRequest(url: URL, method: String, username: String,
                                     password: String, body: Data? = nil) throws -> URLRequest {
        guard !username.isEmpty, !password.isEmpty, url.scheme?.lowercased() == "https" else {
            throw BackupError.webDAVNotConfigured
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 30
        req.httpBody = body
        if body != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let token = Data("\(username):\(password)".utf8).base64EncodedString()
        req.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        return req
    }
}

/// Builds a redacted text diagnostic bundle. The raw input may contain
/// subscription URLs, API secrets, home paths or LAN addresses; `redact` is the
/// single gate that keeps them out of the exported file.
public enum DiagnosticPackage {
    public static func redact(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        let sensitiveKeys = ["secret", "token", "password", "passwd", "authorization", "url", "external-controller", "proxy-provider"]
        for i in lines.indices {
            let lower = lines[i].lowercased()
            if sensitiveKeys.contains(where: { lower.contains($0 + ":") || lower.contains("\"\($0)\"") }) {
                if let colon = lines[i].firstIndex(of: ":") {
                    lines[i] = String(lines[i][...colon]) + " <redacted>"
                }
            }
            var s = lines[i]
            s = s.replacingOccurrences(of: #"https?://[^\s\"']+"#, with: "https://<redacted>", options: .regularExpression)
            s = s.replacingOccurrences(of: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#, with: "1.2.3.4", options: .regularExpression)
            s = s.replacingOccurrences(of: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, with: "user@example.com", options: .regularExpression)
            s = s.replacingOccurrences(of: #"/Users/[^/\s]+"#, with: "/Users/<user>", options: .regularExpression)
            lines[i] = s
        }
        return lines.joined(separator: "\n")
    }

    public static func build(appVersion: String, helperVersion: String, helperInstalled: Bool,
                             reachable: Bool, engineVersion: String, tunOn: Bool, proxyOn: Bool,
                             gatewayOn: Bool, profileCount: Int, nodeCount: Int, ruleCount: Int,
                             configText: String?, appLog: String, kernelLog: String) -> String {
        var out = ""
        out += "# ClashHalo Diagnostic\n"
        out += "App: \(appVersion)\n"
        out += "Helper: \(helperVersion) installed=\(helperInstalled)\n"
        out += "Kernel: reachable=\(reachable) version=\(engineVersion)\n"
        out += "Modes: proxy=\(proxyOn) tun=\(tunOn) gateway=\(gatewayOn)\n"
        out += "Config: profiles=\(profileCount) nodes=\(nodeCount) rules=\(ruleCount)\n"
        if let configText, !configText.isEmpty {
            out += "\n## Config summary\n"
            let lines = configText.components(separatedBy: "\n")
            for line in lines where !line.hasPrefix(" ") && !line.hasPrefix("\t") {
                if let colon = line.firstIndex(of: ":") {
                    let key = String(line[..<colon])
                    let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                    out += "\(key): \(value.isEmpty ? "<block>" : value)\n"
                }
            }
        }
        out += "\n## App log (tail)\n" + tail(appLog, lines: 200) + "\n"
        out += "\n## Kernel log (tail)\n" + tail(kernelLog, lines: 120) + "\n"
        return redact(out)
    }

    private static func tail(_ text: String, lines: Int) -> String {
        text.components(separatedBy: "\n").suffix(lines).joined(separator: "\n")
    }
}
