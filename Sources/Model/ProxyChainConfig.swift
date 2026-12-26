import Foundation

public struct ProxyChainEntry: Equatable {
    public let name: String
    public let dialerProxy: String?
    public let range: Range<Int>
    public let fieldIndent: Int

    public init(name: String, dialerProxy: String?, range: Range<Int>, fieldIndent: Int) {
        self.name = name
        self.dialerProxy = dialerProxy
        self.range = range
        self.fieldIndent = fieldIndent
    }
}

public enum ProxyChainError: LocalizedError, Equatable {
    case noProxiesBlock
    case flowStyleUnsupported
    case unknownProxy(String)
    case cycle(String)
    case invalidName

    public var errorDescription: String? {
        switch self {
        case .noProxiesBlock: return "配置中没有块状 proxies 列表"
        case .flowStyleUnsupported: return "proxies 含 flow 写法（- {…}），暂不支持安全改写"
        case .unknownProxy(let name): return "找不到代理「\(name)」"
        case .cycle(let path): return "会形成代理链循环：\(path)"
        case .invalidName: return "代理名称不能为空"
        }
    }
}

/// Line-aware editor for mihomo `proxies[].dialer-proxy`. It only rewrites the
/// target proxy block and never reserializes the rest of the config.
public enum ProxyChainConfig {
    private static func indent(_ line: String) -> Int {
        line.prefix(while: { $0 == " " || $0 == "\t" }).count
    }

    private static func isTopLevel(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), indent(line) == 0 else { return false }
        return trimmed == "---" || trimmed == "..." || trimmed.contains(":")
    }

    private static func scalarValue(_ raw: String) -> String? {
        let parsed = YamlScalar.parse(raw)
        let value: String
        if let s = parsed as? String { value = s }
        else if let i = parsed as? Int { value = String(i) }
        else if let b = parsed as? Bool { value = String(b) }
        else { value = YamlScalar.stripInlineComment(raw).trimmingCharacters(in: .whitespaces) }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func parse(_ yaml: String) throws -> [ProxyChainEntry] {
        let lines = yaml.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: {
            indent($0) == 0 && $0.trimmingCharacters(in: .whitespaces).hasPrefix("proxies:")
        }) else { throw ProxyChainError.noProxiesBlock }
        let head = YamlScalar.stripInlineComment(lines[start]).trimmingCharacters(in: .whitespaces)
        guard head == "proxies:" else { throw ProxyChainError.flowStyleUnsupported }

        var end = lines.count
        for i in (start + 1)..<lines.count where isTopLevel(lines[i]) {
            end = i; break
        }
        let body = (start + 1)..<end
        let nonEmpty = body.filter {
            let t = lines[$0].trimmingCharacters(in: .whitespaces)
            return !t.isEmpty && !t.hasPrefix("#")
        }
        guard !nonEmpty.isEmpty else { return [] }
        let itemIndent = nonEmpty.map { indent(lines[$0]) }.min() ?? 2
        let starts = nonEmpty.filter { indent(lines[$0]) == itemIndent }
        var entries: [ProxyChainEntry] = []

        for (idx, s) in starts.enumerated() {
            let raw = lines[s].trimmingCharacters(in: .whitespaces)
            guard raw.hasPrefix("-") else { continue }
            let content = raw.dropFirst().trimmingCharacters(in: .whitespaces)
            if content.hasPrefix("{") { throw ProxyChainError.flowStyleUnsupported }
            guard content.hasPrefix("name:") else { throw ProxyChainError.flowStyleUnsupported }
            let nameRaw = String(content.dropFirst("name:".count)).trimmingCharacters(in: .whitespaces)
            guard let name = scalarValue(nameRaw), !name.isEmpty else { throw ProxyChainError.invalidName }
            let entryEnd = idx + 1 < starts.count ? starts[idx + 1] : end
            var dialer: String? = nil
            var fieldIndent = itemIndent + 2
            var sawField = false
            var i = s + 1
            while i < entryEnd {
                let line = lines[i]
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty, !trimmed.hasPrefix("#"), indent(line) > itemIndent {
                    if !sawField { fieldIndent = indent(line); sawField = true }
                    if trimmed.hasPrefix("dialer-proxy:") {
                        let value = String(trimmed.dropFirst("dialer-proxy:".count)).trimmingCharacters(in: .whitespaces)
                        dialer = scalarValue(value)
                    }
                }
                i += 1
            }
            entries.append(ProxyChainEntry(name: name, dialerProxy: dialer,
                                           range: s..<entryEnd, fieldIndent: fieldIndent))
        }
        return entries
    }

    public static func setDialerProxy(target: String, front: String?, in yaml: String) throws -> String {
        let entries = try parse(yaml)
        guard let targetEntry = entries.first(where: { $0.name == target }) else {
            throw ProxyChainError.unknownProxy(target)
        }
        let frontName = front?.trimmingCharacters(in: .whitespaces)
        let resolvedFront = (frontName?.isEmpty ?? true) ? nil : frontName

        if let resolvedFront {
            guard entries.contains(where: { $0.name == resolvedFront }) else {
                throw ProxyChainError.unknownProxy(resolvedFront)
            }
            if resolvedFront == target {
                throw ProxyChainError.cycle("\(target) → \(resolvedFront)")
            }
            // Reject A→B→…→A cycles using the current graph plus the new edge.
            var graph = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.dialerProxy) })
            graph[target] = resolvedFront
            var seen = Set<String>()
            var cursor: String? = resolvedFront
            var path = [target]
            while let cur = cursor {
                if cur == target {
                    path.append(cur)
                    throw ProxyChainError.cycle(path.joined(separator: " → "))
                }
                if !seen.insert(cur).inserted { break }
                path.append(cur)
                cursor = graph[cur] ?? nil
            }
        }

        var lines = yaml.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let range = targetEntry.range
        let prefix = String(repeating: " ", count: targetEntry.fieldIndent)
        var dialerLineIndex: Int? = nil
        for i in (range.lowerBound + 1)..<range.upperBound where i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("dialer-proxy:") { dialerLineIndex = i; break }
        }

        if let resolvedFront {
            let line = "\(prefix)dialer-proxy: \(YamlScalar.quoteIfNeeded(resolvedFront))"
            if let idx = dialerLineIndex {
                lines[idx] = line
            } else {
                lines.insert(line, at: range.lowerBound + 1)
            }
        } else if let idx = dialerLineIndex {
            lines.remove(at: idx)
        }
        return lines.joined(separator: "\n")
    }
}
