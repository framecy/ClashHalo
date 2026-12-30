import Foundation

/// Append-only audit trail of every write to `config.yaml`: who changed which key, from what to what.
///
/// A write that changes nothing is recorded as `(no changes)`, so a missing record is
/// distinguishable from an identical write. Credentials must never reach the log in clear;
/// they are replaced by a fingerprint that still shows that they changed.
enum ConfigWriteAudit {

    static let sensitiveKeys: Set<String> = [
        "secret",
        "authentication",
        "private-key",
        "private-key-passphrase",
    ]

    /// Key *paths* whose values are logged as a fingerprint. A subscription URL
    /// (`proxy-providers.NAME.url`) is a bearer credential for the user's whole node list.
    static let summarizedKeySuffixes: [String] = [
        ".url",
        ".path",
        ".password",
        ".uuid",
        ".auth-key",
    ]

    static func isSummarized(_ keyPath: String) -> Bool {
        let lower = keyPath.lowercased()
        if sensitiveKeys.contains(lower) { return true }
        let leaf = lower.split(separator: ".").last.map(String.init) ?? lower
        if sensitiveKeys.contains(leaf) || leaf == "token" { return true }
        return summarizedKeySuffixes.contains { lower == String($0.dropFirst()) || lower.hasSuffix($0) }
    }

    /// Deterministic fingerprint: equal values must fingerprint equally across runs.
    /// 必须保留全宽 64bit hex，截短会让不同的订阅 URL 撞出同一指纹。
    static func fingerprint(_ value: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "<#%016llx>", hash)
    }

    static let redaction = "<redacted>"

    /// Separate from `app.log`, which is truncated at ~2 MB: this file must still hold the answer
    /// months later.
    static func auditPath() -> String {
        NSHomeDirectory() + "/Library/Logs/ClashHalo/config-writes.log"
    }

    static let maxBytes = 4 * 1024 * 1024

    /// Sensitive values become a fingerprint rather than a constant, so a rotation still leaves a trace.
    static func redactedValue(for key: String, _ value: String) -> String {
        sensitiveKeys.contains(key.lowercased()) ? fingerprint(value) : value
    }

    /// Strip one layer of surrounding quotes. YAML treats quoted and bare forms as the same scalar;
    /// without this, a quoting difference would be logged as a change.
    static func normalizedValue(_ value: String) -> String {
        guard value.count >= 2 else { return value }
        if (value.hasPrefix("'") && value.hasSuffix("'")) ||
           (value.hasPrefix("\"") && value.hasSuffix("\"")) {
            return String(value.dropFirst().dropLast())
        }
        return value
    }

    /// Newlines are collapsed to keep one record per line.
    static func display(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "(absent)" }
        let flattened = value
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        if flattened == redaction { return flattened }
        return flattened.count > 120 ? String(flattened.prefix(120)) + "…" : flattened
    }

    /// Describes each changed key as `key: before → after`. Pure function without I/O.
    static func changes(from old: [String: String], to new: [String: String]) -> [String] {
        var out: [String] = []
        // 路径只标出使用方（url: *source），源值可能在任意模板键下。
        // 两版必须一起追踪：删除 alias 引用的同一次写入也不能把旧源明文带出。
        let protectedSources = credentialSourceKeys(in: [old, new])
        for key in Set(old.keys).union(new.keys).sorted() {
            let before = old[key]
            let after = new[key]
            let normBefore = before.map(normalizedValue)
            let normAfter = after.map(normalizedValue)
            guard normBefore != normAfter else { continue }
            // 使用指纹而不是常量，否则会遮盖凭据轮换。
            let protect = protectedSources.contains(key)
            out.append("\(key): \(render(before, forKey: key, forceSummary: protect)) → \(render(after, forKey: key, forceSummary: protect))")
        }
        return out
    }

    /// Unindented scalar keys only; must mirror the reader in `EngineControl.readConfigFile`.
    /// Comments are stripped with `YamlScalar`, so `100.100.100.100#utun8` survives intact.
    /// Nested blocks are represented as `(block)`.
    static func topLevelScalars(in text: String) -> [String: String] {
        var out: [String: String] = [:]
        for raw in text.components(separatedBy: "\n") {
            guard !raw.isEmpty, !raw.hasPrefix(" "), !raw.hasPrefix("\t") else { continue }
            guard !raw.hasPrefix("#"), let colon = raw.firstIndex(of: ":") else { continue }
            let key = String(raw[raw.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            let value = YamlScalar.stripInlineComment(
                String(raw[raw.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            ).trimmingCharacters(in: .whitespaces)
            out[key] = value.isEmpty ? "(block)" : value
        }
        return out
    }

    /// Keys where the on-disk config disagrees with `profile`, minus those the app itself rewrites
    /// on every apply. An empty result means re-applying would be a no-op.
    ///
    /// Lives here rather than on `AppModel` so tests can compile it without SwiftUI.
    static func drift(before: String, profile: String) -> [String] {
        // Rewritten on every apply by `hardenControllerConfig`, `forceTUNDisabled` and
        // `injectMemoryOptimization`. Counting them as drift would make every apply report differences.
        let intentional: Set<String> = [
            "external-controller",
            "secret",
            "tun.enable",
            "dns.size",
            "dns.cache-max-size",
            "dns.cache-algorithm",
        ]
        let old = flattenedScalars(in: before)
        let new = flattenedScalars(in: profile)
        return changes(from: old, to: new).filter { line in
            guard let colon = line.firstIndex(of: ":") else { return true }
            let key = String(line[line.startIndex..<colon])
            return !intentional.contains(key)
        }
    }

    /// Every scalar key, with nested keys dotted by their parent (`dns.enable`). Drift detection needs
    /// this because `topLevelScalars` renders nested blocks as an opaque `(block)`.
    ///
    /// Sequences are rendered by count only: proxies and rules carry subscription URLs and credentials.
    static func flattenedScalars(in text: String) -> [String: String] {
        var out: [String: String] = [:]
        var stack: [(indent: Int, key: String)] = []
        // Counted per owner, never emitted: the items contain credentials.
        var seqCounts: [String: Int] = [:]
        // 序列项内更深缩进的字段（`- name:` 下的 `server:` / `password:`）属于项本身，必须跳过，
        // 否则节点地址和密码会明文进审计日志，重排序也会被当成漂移。
        var seqItemIndent: Int? = nil
        var blockScalar: (indent: Int, path: String)?

        for raw in text.components(separatedBy: "\n") {
            guard !raw.isEmpty else { continue }
            let indent = raw.prefix(while: { $0 == " " || $0 == "\t" }).count
            let body = raw.trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty, !body.hasPrefix("#") else { continue }

            if let scalar = blockScalar {
                if indent > scalar.indent {
                    out[scalar.path, default: ""] += "\n" + body
                    continue
                }
                blockScalar = nil
            }
            if let si = seqItemIndent {
                if indent > si { continue }
                seqItemIndent = nil
            }
            if body.hasPrefix("- ") || body == "-" {
                if let owner = stack.last {
                    let path = (stack.dropLast().map(\.key) + [owner.key]).joined(separator: ".")
                    seqCounts[path, default: 0] += 1
                }
                seqItemIndent = indent
                continue
            }
            let quotedKey = quotedKeyPrefix(in: body)
            // YAML block 映射的冒号后必须是空白，URL 中的 :// 是内容。
            // 无键行接回父值，防止换行的 anchor scalar 被拆成带凭据的假键。
            let colon = body.indices.first { index in
                guard body[index] == ":" else { return false }
                let next = body.index(after: index)
                return next == body.endIndex || body[next].isWhitespace
            }
            guard quotedKey != nil || colon != nil else {
                if let owner = stack.last, indent > owner.indent {
                    let path = stack.map(\.key).joined(separator: ".")
                    out[path, default: ""] += "\n" + body
                }
                continue
            }
            // 剥掉键的引号，与不带引号的同名键归一。
            let rawKey: String
            let rawValueStart: String.Index
            if let q = quotedKey {
                rawKey = q.key
                rawValueStart = q.afterColon
            } else if let colon {
                rawKey = String(body[body.startIndex..<colon])
                rawValueStart = body.index(after: colon)
            } else {
                continue
            }
            let key = rawKey.trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            let value = YamlScalar.stripInlineComment(
                String(body[rawValueStart...]).trimmingCharacters(in: .whitespaces)
            ).trimmingCharacters(in: .whitespaces)
            while let top = stack.last, top.indent >= indent { stack.removeLast() }
            let path = (stack.map(\.key) + [key]).joined(separator: ".")
            let nodeValue = yamlPayload(in: value)
            if nodeValue.hasPrefix("|") || nodeValue.hasPrefix(">") {
                blockScalar = (indent, path)
            }
            if nodeValue.isEmpty {
                // `defaults: &d` / `!!map &d` 仍是块头，不能让子字段掉到顶层。
                stack.append((indent, key))
                out[path] = value.isEmpty ? "(block)" : value
            } else {
                // 必须保留引号供 alias 词法分析，否则 '*name' 会被当成真实引用；changes 会统一做引号归一。
                out[path] = value
            }
        }
        for (path, count) in seqCounts {
            out[path] = "(seq: \(count))"
        }
        return out
    }

    /// 行首是带引号的键时，返回剥引号后的键名与键分隔冒号之后的位置，否则返回 nil。
    ///
    /// profile 与运行配置对同一个键的引号写法可以不同，不归一会让同一 provider 的指纹对不上。
    /// 转义只处理 `''`、`\"` 和 `\\`，不承诺完整 YAML 语义。
    /// 畸形行返回 nil 并退回裸键路径：宁可键名不干净，也不丢掉这一行。
    static func quotedKeyPrefix(in body: String) -> (key: String, afterColon: String.Index)? {
        guard let first = body.first, first == "\"" || first == "'" else { return nil }
        var idx = body.index(after: body.startIndex)
        var close: String.Index? = nil
        while idx < body.endIndex {
            let c = body[idx]
            if c == first {
                // 单引号内的 `''` 是转义，成对跳过。
                if first == "'",
                   let next = body.index(idx, offsetBy: 1, limitedBy: body.endIndex),
                   body[next] == "'" {
                    idx = body.index(after: next)
                    continue
                }
                if first == "\"", body[body.index(before: idx)] == "\\" {
                    idx = body.index(after: idx)
                    continue
                }
                close = idx
                break
            }
            idx = body.index(after: idx)
        }
        guard let close else { return nil }
        var cursor = body.index(after: close)
        while cursor < body.endIndex, body[cursor] == " " || body[cursor] == "\t" {
            cursor = body.index(after: cursor)
        }
        guard cursor < body.endIndex, body[cursor] == ":" else { return nil }
        let inner = String(body[body.index(after: body.startIndex)..<close])
        let key: String
        if first == "'" {
            key = inner.replacingOccurrences(of: "''", with: "'")
        } else {
            key = inner
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        return (key, body.index(after: cursor))
    }

    /// Credential-shaped values are reduced to a fingerprint: logging a provider URL verbatim would
    /// put a live subscription token into a file nobody treats as a secret.
    static func render(_ value: String?, forKey key: String, forceSummary: Bool = false) -> String {
        guard let value else { return display(value) }
        let node = yamlPayload(in: value)
        let payload = normalizedValue(node)
        let flow = node.hasPrefix("{") || node.hasPrefix("[")
        // 订阅 URL 本身就是凭据，不能依赖字段名恰好叫 url，所以所有 HTTP(S) 值都按凭据处理。
        let url = payload.lowercased().hasPrefix("https://") || payload.lowercased().hasPrefix("http://")
        if forceSummary || isSummarized(key) || url || (flow && containsEmbeddedCredential(node)) {
            guard value != "(absent)", value != "(block)", !value.hasPrefix("(seq") else {
                return display(value)
            }
            // 装饰不是值：&source、!!str 和引号不应改变相同 URL 的指纹。
            return fingerprint(payload.isEmpty ? value : payload)
        }
        return display(value)
    }

    /// 只拆 YAML node properties，不执行 tag，也不展开 alias。
    /// `!<tag:yaml.org,2002:map>` 中的逗号不是 flow 分隔符。
    private static func yamlPayload(in raw: String) -> String {
        var rest = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = rest.first, first == "&" || first == "!" {
            let end: String.Index
            if rest.hasPrefix("!<"), let close = rest.firstIndex(of: ">") {
                end = rest.index(after: close)
            } else {
                end = rest.firstIndex { $0.isWhitespace || "{}[],".contains($0) } ?? rest.endIndex
            }
            guard end > rest.startIndex else { break }
            rest = String(rest[end...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return rest
    }

    /// 凭据字段引用 alias 时，保护对应 anchor 所在的键。两版的键路径取并集。
    private static func credentialSourceKeys(in revisions: [[String: String]]) -> Set<String> {
        var definitions: [String: Set<String>] = [:]
        var valuesByKey: [String: [String]] = [:]
        var pending: [String] = []
        for revision in revisions {
            for (key, value) in revision {
                valuesByKey[key, default: []].append(value)
                for name in yamlReferenceNames(in: value, marker: "&") {
                    definitions[name, default: []].insert(key)
                }
                if isSummarized(key) {
                    pending += yamlReferenceNames(in: value, marker: "*")
                } else {
                    // 只沿凭据字段追踪，flow 中无关的 `interval: *seconds` 仍保持可读。
                    for credential in embeddedCredentialValues(value) {
                        pending += yamlReferenceNames(in: credential, marker: "*")
                    }
                }
            }
        }
        var visited: Set<String> = []
        var protected: Set<String> = []
        while let name = pending.popLast() {
            guard visited.insert(name).inserted else { continue } // 循环/重复引用有界
            for key in definitions[name] ?? [] {
                protected.insert(key)
                for value in valuesByKey[key] ?? [] {
                    pending += yamlReferenceNames(in: value, marker: "*")
                }
            }
        }
        return protected
    }

    /// 轻量词法扫描：引号里的 "*name" 是文本，URL query 的 & 也不是 anchor。
    private static func yamlReferenceNames(in value: String, marker: Character) -> [String] {
        let chars = Array(value)
        var names: [String] = []
        var quote: Character?
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if let q = quote {
                if q == "\"" && c == "\\" { i += 2; continue }
                if c == q {
                    if q == "'", i + 1 < chars.count, chars[i + 1] == q { i += 2; continue }
                    quote = nil
                }
                i += 1
                continue
            }
            if c == "\"" || c == "'" { quote = c; i += 1; continue }
            if c == marker, i == 0 || chars[i - 1].isWhitespace || "{[, :".contains(chars[i - 1]) {
                let start = i + 1
                var end = start
                while end < chars.count, !chars[end].isWhitespace, !"{}[],".contains(chars[end]) { end += 1 }
                if end > start { names.append(String(chars[start..<end])) }
                i = end
            } else {
                i += 1
            }
        }
        return names
    }

    /// 返回 flow 映射中凭据字段的值。不能按子串找 `url:`，否则会把说明文本误当字段。
    private static func embeddedCredentialValues(_ raw: String) -> [String] {
        let value = yamlPayload(in: raw)
        guard value.hasPrefix("{") || value.hasPrefix("[") else { return [] }
        let chars = Array(value)
        var results: [String] = []
        var quote: Character?
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if let q = quote {
                if q == "\"" && c == "\\" { i += 2; continue }
                if c == q {
                    if q == "'", i + 1 < chars.count, chars[i + 1] == q { i += 2; continue }
                    quote = nil
                }
                i += 1
                continue
            }
            if c == "{" || c == "," {
                var start = i + 1
                while start < chars.count, chars[start].isWhitespace { start += 1 }
                var end = start
                var key = ""
                if start < chars.count, chars[start] == "\"" || chars[start] == "'" {
                    let q = chars[start]
                    end = start + 1
                    while end < chars.count, chars[end] != q { end += 1 }
                    if end < chars.count { key = String(chars[(start + 1)..<end]); end += 1 }
                } else {
                    while end < chars.count, !chars[end].isWhitespace, !":={}[],".contains(chars[end]) { end += 1 }
                    key = String(chars[start..<end])
                }
                while end < chars.count, chars[end].isWhitespace { end += 1 }
                if end < chars.count, chars[end] == ":" || chars[end] == "=", isSummarized(key) {
                    let content = end + 1
                    let stop = flowValueEnd(in: chars, from: content)
                    results.append(String(chars[content..<stop]).trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
            if c == "\"" || c == "'" { quote = c }
            i += 1
        }
        return results
    }

    private static func flowValueEnd(in chars: [Character], from start: Int) -> Int {
        var depth = 0
        var quote: Character?
        var i = start
        while i < chars.count {
            let c = chars[i]
            if let q = quote {
                if q == "\"" && c == "\\" { i += 2; continue }
                if c == q {
                    if q == "'", i + 1 < chars.count, chars[i + 1] == q { i += 2; continue }
                    quote = nil
                }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if c == "{" || c == "[" {
                depth += 1
            } else if c == "}" || c == "]" {
                if depth == 0 { return i }
                depth -= 1
            } else if c == "," && depth == 0 {
                return i
            }
            i += 1
        }
        return chars.count
    }

    static func containsEmbeddedCredential(_ value: String) -> Bool {
        !embeddedCredentialValues(value).isEmpty
    }

    /// Never throws: an audit log must not be able to break the config write it observes.
    nonisolated static func record(writer: String, path: String, changes: [String]) {
        let dir = NSHomeDirectory() + "/Library/Logs/ClashHalo"
        let file = auditPath()
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let attrs = try? fm.attributesOfItem(atPath: file),
           let size = attrs[.size] as? NSNumber,
           size.intValue > maxBytes {
            try? fm.removeItem(atPath: file)
            append("[audit] rotated at \(size.intValue) bytes", to: file)
        }
        let file_ = (path as NSString).lastPathComponent
        if changes.isEmpty {
            append("\(writer) | \(file_) | (no changes)", to: file)
        } else {
            for change in changes {
                append("\(writer) | \(file_) | \(change)", to: file)
            }
        }
    }

    private nonisolated static func append(_ body: String, to file: String) {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "[\(df.string(from: Date()))] \(body)\n"
        guard let data = line.data(using: .utf8) else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: file) {
            try? data.write(to: URL(fileURLWithPath: file), options: .atomic)
            return
        }
        guard let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: file)) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }
}
