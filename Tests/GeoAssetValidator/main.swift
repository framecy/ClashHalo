import Foundation

var failures = 0
var checks = 0

func expect(_ cond: Bool, _ msg: String) {
    checks += 1
    if cond { print("✓ \(msg)") } else { failures += 1; print("✗ FAIL: \(msg)") }
}

let marker = [UInt8]([0xAB, 0xCD, 0xEF] + Array("MaxMind.com".utf8))

// 1. Valid marker inside metadata trailer window -> true
var tailValid = [UInt8](repeating: 0x55, count: 4096)
tailValid.append(contentsOf: marker)
tailValid.append(contentsOf: Array("metadata_payload".utf8))
expect(GeoAssetValidator.containsMaxMindMarker(inTailBytes: tailValid), "含二进制魔数 + MaxMind.com 标记的元数据尾部判定为有效")

// 2. Plain string "MaxMind.com" WITHOUT binary \xAB\xCD\xEF prefix (e.g. HTML/404 page) -> false
var textOnly = [UInt8](repeating: 0x20, count: 100)
textOnly.append(contentsOf: Array("MaxMind.com error page".utf8))
expect(!GeoAssetValidator.containsMaxMindMarker(inTailBytes: textOnly), "普通文本包含 MaxMind.com 但无二进制魔数前缀时不误判为真 MMDB")

// 3. Marker far away / only in body vs tail detection
var wrongOrder = marker.reversed().map { $0 }
expect(!GeoAssetValidator.containsMaxMindMarker(inTailBytes: [UInt8](wrongOrder)), "字节倒序不匹配")

// 4. looksLikeValidGeoSiteData rejects HTML error page & tiny file
let htmlBytes = [UInt8]("<!DOCTYPE html>".utf8)
expect(!GeoAssetValidator.looksLikeValidGeoSiteData(size: 2_000_000, headBytes: htmlBytes), "HTML 错误页即使超过 1MB 也不判为 GeoSite.dat")
expect(!GeoAssetValidator.looksLikeValidGeoSiteData(size: 79, headBytes: htmlBytes), "79 字节 404 响应体不判为 GeoSite.dat")

// 5. File-level check with temporary fixture files (self-contained, no live state dependency)
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("geo-validator-test-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }

let fakeMMDB = tmp.appendingPathComponent("fake.metadb")
var fakeData = Data(repeating: 0x57, count: 1_300_000)   // >1MB, like the misnamed V2Ray GeoIP.dat
fakeData.append(Data("Country\u{03}\u{40}".utf8))          // dat-like trailer, no MMDB magic
try! fakeData.write(to: fakeMMDB)
expect(!GeoAssetValidator.isValidAsset(name: "geoip.metadb", atPath: fakeMMDB.path),
       "1.3MB 但无 MaxMind 魔数的伪 geoip.metadb 被识别为无效（复刻线上事故）")

let realMMDB = tmp.appendingPathComponent("geoip.metadb")
var realData = Data(repeating: 0x42, count: 2_000_000)
realData.append(Data(marker))
realData.append(Data("db_meta".utf8))
try! realData.write(to: realMMDB)
expect(GeoAssetValidator.isValidAsset(name: "geoip.metadb", atPath: realMMDB.path),
       "含 MaxMind 元数据魔数的 .metadb 被识别为有效")

if failures == 0 {
    print("PASS \(checks) 断言")
} else {
    print("FAIL \(failures)/\(checks)")
}
fflush(stdout)
exit(failures == 0 ? 0 : 1)
