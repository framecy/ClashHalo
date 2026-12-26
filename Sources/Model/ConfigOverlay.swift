import Foundation

/// A small, explicit overlay layer applied after a profile is running. It is
/// deliberately limited to top-level scalars and one-level nested mappings /
/// flow arrays so the existing line-aware YAML writer (and its comment-preserving
/// round-trip) remains the single write path.
public enum ConfigOverlay {
    public static func parse(_ yaml: String) -> [String: Any] {
        var result: [String: Any] = [:]
        var parent: String? = nil
        var nested: [String: Any] = [:]

        func flush() {
            if let parent, !nested.isEmpty { result[parent] = nested }
            parent = nil
            nested = [:]
        }

        for raw in yaml.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indent = raw.prefix(while: { $0 == " " || $0 == "\t" }).count
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            if indent == 0 {
                flush()
                if value.isEmpty {
                    parent = key
                } else {
                    result[key] = YamlScalar.parse(value)
                }
            } else if parent != nil {
                nested[key] = YamlScalar.parse(value)
            }
        }
        flush()
        return result
    }

    public static func isEmpty(_ parsed: [String: Any]) -> Bool { parsed.isEmpty }
}

/// File-backed overlay with a one-step history copy. Applying is still done by
/// the caller through the existing backup → validate → reload transaction.
public enum ConfigOverlayStore {
    public static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return base.appendingPathComponent("ClashHalo/overrides.yaml")
    }

    public static var backupURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("overrides.yaml.prev")
    }

    public static func load() -> String {
        (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
    }

    public static func loadBackup() -> String? {
        try? String(contentsOf: backupURL, encoding: .utf8)
    }

    public static func save(_ text: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: fileURL.deletingLastPathComponent().path,
                               withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        if fm.fileExists(atPath: fileURL.path) {
            try? fm.removeItem(at: backupURL)
            try? fm.copyItem(at: fileURL, to: backupURL)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
        }
        try text.write(to: fileURL, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
