import Foundation

/// 一次 `mihomo -t` 校验的判定结果。
///
/// 为什么必须是三态而不是 `String?`：`-t` 的**退出码**把两类完全不同的失败
/// 混在一起 ——
///
///  * 配置本身写错了（重复的 key、坏掉的 proxy-group 引用、写歪的缩进）；
///  * 校验这个**动作**没能完成（geo 数据下载不到、离线环境、目标规则里的
///    域名解析不出来）。
///
/// 线上实测（1.6.0，build 155）的现场是第二种：`geoip.metadb` 只有 79 字节，
/// `-t` 于是每次都要去 `cdn.jsdelivr.net` 下载新的，失败即整体 exit 1。旧实现
/// 把任何非零退出都读成「配置无效」，于是用户在设置页改的每一项都被整份回滚，
/// 离线时连「打开一个开关」都做不到 —— 明明是网络的问题，报的却是自己配置
/// 写坏了。
///
/// 三态让调用方把「拒绝写入」和「无法确认，照写」分开：只有 `.invalid` 是否定
/// 结论，`.unavailable` 只降级成一条警告。
enum ConfigValidation: Equatable {
    /// 通过。
    case valid
    /// 配置内容本身不合法：必须拒绝这笔写入。
    case invalid(String)
    /// 校验无法完成（离线 / geo 数据缺失 / 解析超时）：不能据此否定配置。
    case unavailable(String)

    /// 内核/校验给出的原始错误文本（通过时为 nil）。
    var message: String? {
        switch self {
        case .valid: return nil
        case .invalid(let m), .unavailable(let m): return m
        }
    }

    /// 是否应当阻止写入。`.unavailable` 不阻止 —— 那是网络的错，不是配置的错。
    var blocksWrite: Bool {
        if case .invalid = self { return true }
        return false
    }

    var isEnvironmentFailure: Bool {
        if case .unavailable = self { return true }
        return false
    }
}

/// 把 `mihomo -t` 的原始输出翻译成 `ConfigValidation`。纯逻辑，便于回归。
///
/// 解析口径是 mihomo 的 logfmt：`time="…" level=error msg="…"`。旧实现用
/// `msg="[^"]+"` 取值，遇到被测消息里的**内层引号**就截断 —— 实测把
/// `can't download MMDB: Get "https://…": dial tcp …` 截成了 `can't download
/// MMDB: Get \`，用户拿到的错误信息是个残句，连"是网络问题"都看不出来。
/// 所以这里按 logfmt 的转义规则（`\"` `\\` `\n` `\t`）解析整段引号内容。
enum ConfigValidationReport {

    /// 判定一次 `-t` 运行的结果。
    ///
    /// - Parameters:
    ///   - exitStatus: 进程退出码（0 = 通过）。
    ///   - output: stdout + stderr 合并后的全部输出。
    static func classify(exitStatus: Int32, output: String) -> ConfigValidation {
        if exitStatus == 0 { return .valid }
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // 混着来的可能有多条：取最后一条 error（内核通常把致命错误放最后）。
        let errorLine = lines.last { $0.contains("level=error") }
        var message = errorLine.flatMap { logfmtMessage(in: $0) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if message?.isEmpty ?? true {
            message = errorLine ?? nonEmptyLines(lines).last
        }
        guard let text = message, !text.isEmpty else {
            return .invalid("配置校验失败（退出码 \(exitStatus)，无输出）")
        }
        return isEnvironmentFailure(text) ? .unavailable(text) : .invalid(text)
    }

    /// 这条错误是否属于「环境原因」—— 同一份配置换个网络/补齐 geo 数据就能过。
    ///
    /// 判据只认**明确的传输层/数据源**措辞，不认泛泛的 "error"：把真的配置错误
    /// 误判成环境问题，就等于让坏配置越过校验写进磁盘。
    static func isEnvironmentFailure(_ message: String) -> Bool {
        let m = message.lowercased()
        // geo 数据（MMDB / GeoIP / GeoSite / ASN）拿不到：离线与 CDN 抽风的共同形态。
        if m.contains("can't download") || m.contains("cannot download") { return true }
        if m.contains("mmdb") && (m.contains("download") || m.contains("invalid")) { return true }
        // 传输层。
        for marker in ["dial tcp", "no such host", "i/o timeout", "connection refused",
                       "connection reset", "network is unreachable", "context deadline exceeded",
                       "tls handshake", "certificate", "timeout awaiting response",
                       "proxyconnect tcp", "server misbehaving", "eof"] {
            if m.contains(marker) { return true }
        }
        return false
    }

    /// 从一行 logfmt 里取出 `msg="…"` 的值，按 logfmt 规则反转义。
    ///
    /// 未闭合的引号（输出被截断、进程被信号杀掉）返回 nil，而不是返回半句话 ——
    /// 半句错误信息比没有错误信息更容易误导。
    static func logfmtMessage(in line: String) -> String? {
        guard let key = line.range(of: "msg=\"") else { return nil }
        var out = ""
        var escaped = false
        for ch in line[key.upperBound...] {
            if escaped {
                switch ch {
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "r": out.append("\r")
                default: out.append(ch)   // \" \\ 以及未知转义一律取字面量
                }
                escaped = false
                continue
            }
            if ch == "\\" { escaped = true; continue }
            if ch == "\"" { return out.isEmpty ? nil : out }
            out.append(ch)
        }
        return nil
    }

    private static func nonEmptyLines(_ lines: [String]) -> [String] {
        lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}
