import Foundation

/// GeoIP / MMDB / GeoSite 资产的有效性校验（纯逻辑，只读本地文件头尾，不联网、无 MainActor）。
///
/// 事故背景（2026-12-29 虚拟机首装实测）：开发机 `~/.config/mihomo/geoip.metadb`
/// 里其实是一份 GeoIP.dat 格式的数据（大小 1.28 MB，没有 MaxMind 元数据段），
/// `make.sh` 原样拷进 App 当 `geoip.metadb` 发布。`installGeoAssets()` 只检查
/// 字节数 >= 1,000,000 就判定它是好库并反复铺进数据目录，而 mihomo 每次读到都报
/// `MMDB invalid, remove and download` 删掉并强制重新下载 country.mmdb —— 一旦
/// 离线或网络出口不通（例如配置自带 `interface-name: en1` 指向无网络接口），导入即失败。
public enum GeoAssetValidator {

    /// MaxMind DB 二进制格式的规范元数据段标记：`0xAB 0xCD 0xEF "MaxMind.com"`。
    /// 规范要求元数据段位于文件末尾最后一个元数据标记处（通常在末尾 512KB 内）。
    private static let maxMindMarker: [UInt8] = [0xAB, 0xCD, 0xEF] + Array("MaxMind.com".utf8)

    /// 读取文件尾部最多 `maxScanBytes`（默认 512 KB）检查 MaxMind 元数据魔数。
    /// 避免读整个 7MB 数据库，开销 < 1ms。
    public static func hasMaxMindMetadata(atPath path: String, maxScanBytes: Int = 512 * 1024) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size >= UInt64(maxMindMarker.count + 16) else {
            return false
        }
        let window = min(UInt64(max(1024, maxScanBytes)), size)
        do {
            try handle.seek(toOffset: size - window)
            guard let tail = try handle.read(upToCount: Int(window)), !tail.isEmpty else { return false }
            let bytes = [UInt8](tail)
            // 从后往前找最后一个元数据标记（MaxMind 库正文中也可能含有偶发字节，尾部才是真元数据）
            return containsSubsequenceBackwards(bytes, pattern: maxMindMarker)
        } catch {
            return false
        }
    }

    /// 纯字节判定：给定文件尾部窗口字节，判定是否含有合法的 MaxMind 元数据标记。
    /// 便于纯逻辑回归测试不依赖开发机实时文件。
    public static func containsMaxMindMarker(inTailBytes bytes: [UInt8]) -> Bool {
        containsSubsequenceBackwards(bytes, pattern: maxMindMarker)
    }

    private static func containsSubsequenceBackwards(_ haystack: [UInt8], pattern: [UInt8]) -> Bool {
        guard pattern.count <= haystack.count, !pattern.isEmpty else { return false }
        let lastStart = haystack.count - pattern.count
        if lastStart < 0 { return false }
        var i = lastStart
        while i >= 0 {
            var match = true
            for j in 0..<pattern.count where haystack[i + j] != pattern[j] {
                match = false
                break
            }
            if match { return true }
            if i == 0 { break }
            i -= 1
        }
        return false
    }

    /// GeoSite.dat（V2Ray protobuf）魔数与最低尺寸校验。
    /// GeoSite.dat 首字节通常是 protobuf tag，正常文件远大于 1 MB 且含 `geosite` 数据块。
    public static func looksLikeValidGeoSiteData(size: Int, headBytes: [UInt8]) -> Bool {
        guard size >= 1_000_000, headBytes.count >= 4 else { return false }
        // GeoSite.dat 是 protobuf message: 第一个 tag 不为 0、文件首段非 HTML/JSON 文本
        let first = headBytes[0]
        if first == 0 { return false }
        let headText = String(bytes: headBytes.prefix(64), encoding: .utf8) ?? ""
        let lower = headText.lowercased()
        if lower.hasPrefix("<!doctype") || lower.hasPrefix("<html") || lower.hasPrefix("{") {
            return false
        }
        return true
    }

    /// 综合判定一个 geo 资产文件是否有效（按文件名/类型分流）。
    public static func isValidAsset(name: String, atPath path: String) -> Bool {
        let fm = FileManager.default
        guard let sizeNum = (try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber else { return false }
        let size = sizeNum.intValue
        let lower = name.lowercased()
        if lower.hasSuffix(".metadb") || lower.hasSuffix(".mmdb") {
            // MMDB 格式真库至少 1MB 且必须含 MaxMind 元数据魔数（ASN.mmdb 也适用）
            return size >= 50_000 && hasMaxMindMetadata(atPath: path)
        }
        if lower.hasSuffix(".dat") {
            guard size >= 1_000_000, let h = FileHandle(forReadingAtPath: path) else { return false }
            defer { try? h.close() }
            let head = (try? h.read(upToCount: 64)) ?? Data()
            return looksLikeValidGeoSiteData(size: size, headBytes: [UInt8](head))
        }
        return size >= 50_000
    }

    /// 从 URL 推断该 mmdb 资产在数据目录下可能被 mihomo 使用的本地文件名集合。
    /// 实测 mihomo v1.19.34 在 `geox-url.mmdb` 指向 `country.mmdb` 或 `geoip.metadb` 时，
    /// 本地 `geoip.metadb` / `Country.mmdb` / `country.mmdb` 三者互为回退。为了能同时覆盖
    /// `geoip.metadb` 与 `country.mmdb` 两类订阅 URL，铺设内置库时同步铺一份 `Country.mmdb` 别名副本
    /// （并在本地已有用户下载的有效库时不覆盖）。
    public static let mmdbLocalNames = ["geoip.metadb", "Country.mmdb"]
}
