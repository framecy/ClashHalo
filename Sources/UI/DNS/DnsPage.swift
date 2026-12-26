import SwiftUI

// MARK: - DNS (resolver query + Fake-IP from live connections)

struct DnsPage: View {
    @EnvironmentObject var M: AppModel
    @State private var query = ""
    @State private var queryType = "A"
    @State private var result = ""
    @State private var elapsedMs: Int? = nil
    @State private var resolving = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: DS.Spacing.l) {
                    // DNS settings (editable) — 顶部曾有硬编码的假统计(平均解析/池/缓存),
                    // mihomo 无对应统计端点, 已移除以免误导; 真实信息见下方 Fake-IP 映射。
                    Card(title: "DNS 服务器", icon: "server.rack") {
                        VStack(spacing: 2) {
                            NToggle("启用 DNS", "dns", "enable")
                            NToggle("IPv6 解析", "dns", "ipv6")
                            NPicker("增强模式", "dns", "enhanced-mode", [("fake-ip","Fake-IP"),("redir-host","Redir-Host")])
                            NText("Fake-IP 段", "dns", "fake-ip-range", placeholder: "198.18.0.1/16")
                            NText("监听地址", "dns", "listen", placeholder: "0.0.0.0:53")
                            NList("上游 (nameserver)", "dns", "nameserver", placeholder: "https://1.1.1.1/dns-query")
                            NList("Fake-IP 过滤", "dns", "fake-ip-filter", placeholder: "*.lan")
                        }
                        Text("Fake-IP 为代理域名返回保留段虚拟 IP，避免 DNS 泄漏；上游支持 DoH/DoT/DoQ/UDP。")
                            .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.s)
                    }

                    Card(title: "DNS 解析测试", icon: "magnifyingglass") {
                        VStack(alignment: .leading, spacing: DS.Spacing.s) {
                            let dnsConfig = (M.configs["dns"] as? [String: Any]) ?? [:]
                            if let fakeRange = dnsConfig["fake-ip-range"] as? String, !fakeRange.isEmpty {
                                Text("Fake-IP 段：\(fakeRange)")
                                    .font(.dsMono).foregroundColor(.secondary)
                            }
                            DSSegmentedControl(selection: $queryType, choices: [
                                DSChoice("A", "A"), DSChoice("AAAA", "AAAA"), DSChoice("CNAME", "CNAME"),
                                DSChoice("TXT", "TXT"), DSChoice("HTTPS", "HTTPS")
                            ])
                            .frame(maxWidth: 360)
                            HStack(spacing: DS.Spacing.s) {
                                TextField("输入域名，如 google.com", text: $query)
                                    .inputStyle()
                                    .onSubmit { Task { await resolve() } }
                                Button { Task { await resolve() } } label: {
                                    if resolving { ProgressView().controlSize(.small) } else { Text("解析") }
                                }
                                .dsButton()
                                .disabled(query.isEmpty || resolving)
                            }
                            if !result.isEmpty {
                                if let elapsedMs {
                                    Text("耗时 \(elapsedMs) ms · 类型 \(queryType)")
                                        .font(.dsCaption).foregroundColor(.secondary)
                                }
                                Text(result).font(.dsMono).foregroundColor(.secondary)
                                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }

                    // Fake-IP mappings observed in live connections — reuse the
                    // shared AppModel cache populated by the connections / gateway
                    // pollers. Do NOT start a second ConnectionsViewModel here
                    // (that used to double /connections traffic every 1.5s).
                    let fakeip = M.cachedConns.filter { $0.dstIP.hasPrefix("198.18.") || $0.dstIP.hasPrefix("198.19.") }
                    Card(title: "Fake-IP 映射 · \(fakeip.count)（来自活跃连接）") {
                        if fakeip.isEmpty {
                            Text("当前无 Fake-IP 连接（需内核启用 dns.enhanced-mode: fake-ip 且有代理流量；打开「连接」页可刷新映射）")
                                .font(.dsBody).foregroundColor(.secondary)
                        } else {
                            VStack(spacing: DS.Spacing.xs) {
                                ForEach(fakeip.prefix(50)) { c in
                                    HStack {
                                        Text(c.host).font(.dsBody).lineLimit(1)
                                        Spacer(minLength: 0)
                                        Text(c.dstIP).font(.dsMono).foregroundColor(DS.Palette.accent)
                                    }
                                }
                                // P3：截断必须说出来，否则用户以为映射只有 50 条。
                                if fakeip.count > 50 {
                                    Text("仅显示前 50 条（共 \(fakeip.count) 条）")
                                        .font(.dsCaption).foregroundColor(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, DS.Spacing.xl).padding(.bottom, DS.Spacing.xxl)
            }
        }
    }
    private func resolve() async {
        resolving = true; defer { resolving = false }
        let started = Date()
        let outcome = await M.api.dnsQuery(name: query, type: queryType)
        elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
        switch outcome {
        case .success(let answers):
            result = answers.map { answer in
                let ttl = answer.ttl.isEmpty ? "" : " TTL \(answer.ttl)"
                return "\(answer.type) \(answer.data)\(ttl)"
            }.joined(separator: "\n")
        case .noRecords:
            result = "无 A 记录"
        case .unauthorized:
            result = "鉴权失败：API 密钥不匹配（HTTP 401/403）"
        case .timeout:
            result = "解析超时"
        case .error(let message):
            result = "解析失败：\(message)"
        }
    }
}

