import Foundation
import Darwin

var failures = 0, assertions = 0
func expect(_ c: Bool, _ m: String) {
    assertions += 1
    if c { print("✓ \(m)") } else { failures += 1; print("FAIL: \(m)") }
}

expect(SettingsSearch.matches(query: "", cardTitle: "菜单栏", label: "显示策略组选择", key: "menuBarGroups"),
       "空查询显示全部")
expect(SettingsSearch.matches(query: "菜单", cardTitle: "菜单栏", label: "显示策略组选择", key: "menuBarGroups"),
       "卡片标题匹配")
expect(SettingsSearch.matches(query: "策略组", cardTitle: "菜单栏", label: "显示策略组选择", key: "menuBarGroups"),
       "行标签匹配")
expect(SettingsSearch.matches(query: "log-level", cardTitle: "路由与连接", label: "日志级别", key: "log-level"),
       "配置键匹配")
expect(!SettingsSearch.matches(query: "不存在的项", cardTitle: "菜单栏", label: "显示策略组选择", key: "menuBarGroups"),
       "无匹配返回 false")

expect(SettingsSearch.isCardVisible(query: "下载源", cardTitle: "GEO 下载源",
                                   rows: [("GeoIP", "geox-url.geoip")]),
       "卡片标题匹配时卡片可见")
expect(SettingsSearch.isRowVisible(query: "下载源", cardTitle: "GEO 下载源",
                                  label: "GeoIP", key: "geox-url.geoip"),
       "卡片标题匹配时卡片内行不被隐藏（审查 P0-1）")
expect(SettingsSearch.isRowVisible(query: "GeoSite", cardTitle: "GEO 下载源",
                                  label: "GeoSite", key: "geox-url.geosite"),
       "行关键词命中时该行可见")
expect(!SettingsSearch.isRowVisible(query: "GeoSite", cardTitle: "GEO 下载源",
                                   label: "GeoIP", key: "geox-url.geoip"),
       "非命中行在部分搜索时隐藏")

expect(SettingsDefaults.bool(for: "ipv6") == true, "ipv6 默认开")
expect(SettingsDefaults.bool(for: "tcp-concurrent") == false, "tcp-concurrent 默认关")
expect(SettingsDefaults.bool(for: "unknown-key") == nil, "未知布尔键无默认")
expect(SettingsDefaults.string(for: "log-level") == "info", "log-level 默认 info")
expect(SettingsDefaults.string(for: "find-process-mode") == "strict", "find-process-mode 默认 strict")
expect(SettingsDefaults.string(for: "interface-name") == "", "interface-name 默认空")
expect(SettingsDefaults.string(for: "bind-address") == "*", "bind-address 默认 *")
expect(SettingsDefaults.int(for: "geo-update-interval") == 24, "geo-update-interval 默认 24")
expect(SettingsDefaults.int(for: "keep-alive-interval") == 15, "keep-alive-interval 默认 15")
expect(SettingsDefaults.int(for: "keep-alive-idle") == 600, "keep-alive-idle 默认 600")
expect(SettingsDefaults.int(for: "unknown-int") == nil, "未知数字键无默认")

print(failures == 0 ? "PASS \(assertions) 断言" : "FAIL \(failures)/\(assertions)")
fflush(stdout)
exit(failures == 0 ? 0 : 1)
