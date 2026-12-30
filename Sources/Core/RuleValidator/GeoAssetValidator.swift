import Foundation

/// GeoIP / MMDB / GeoSite 资产的有效性校验。
///
/// 不能只看字节数：把 GeoIP.dat 格式的数据当 `geoip.metadb` 铺进数据目录，mihomo 每次都报
/// `MMDB invalid, remove and download` 并强制重新下载，离线时导入即失败。
public enum GeoAssetValidator {

    /// MaxMind DB 的元数据段标记，规范要求位于文件末尾最后一个标记处（通常在末尾 512KB 内）。
    private static let maxMindMarker: [UInt8] = [0xAB, 0xCD, 0xEF] + Array("MaxMind.com".utf8)

    /// 只读文件尾部，避免读整个 7MB 数据库。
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
            // 从后往前找：库正文中也可能含有偶发字节，尾部才是真元数据
            return containsSubsequenceBackwards(bytes, pattern: maxMindMarker)
        } catch {
            return false
        }
    }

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

    /// 首字节是 protobuf tag，不为 0；正常文件远大于 1 MB。
    public static func looksLikeValidGeoSiteData(size: Int, headBytes: [UInt8]) -> Bool {
        guard size >= 1_000_000, headBytes.count >= 4 else { return false }
        let first = headBytes[0]
        if first == 0 { return false }
        let headText = String(bytes: headBytes.prefix(64), encoding: .utf8) ?? ""
        let lower = headText.lowercased()
        if lower.hasPrefix("<!doctype") || lower.hasPrefix("<html") || lower.hasPrefix("{") {
            return false
        }
        return true
    }

    public static func isValidAsset(name: String, atPath path: String) -> Bool {
        let fm = FileManager.default
        guard let sizeNum = (try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber else { return false }
        let size = sizeNum.intValue
        let lower = name.lowercased()
        if lower.hasSuffix(".metadb") || lower.hasSuffix(".mmdb") {
            // 必须含 MaxMind 元数据魔数，不能只看大小（ASN.mmdb 也适用）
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

    /// mihomo 对本地 `geoip.metadb` / `Country.mmdb` / `country.mmdb` 三者互为回退。
    /// 铺设内置库时同步铺一份 `Country.mmdb` 别名，才能同时覆盖两类订阅 URL。
    public static let mmdbLocalNames = ["geoip.metadb", "Country.mmdb"]
}
