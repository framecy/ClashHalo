import Foundation
import Darwin

var failures = 0
var assertions = 0

func expect(_ condition: Bool, _ message: String) {
    assertions += 1
    if condition { print("✓ \(message)") }
    else { failures += 1; print("FAIL: \(message)") }
}

// MARK: - Logical rules and extended actions

let logicalLine = "  - AND,((DOMAIN,example.com),(NETWORK,TCP)),REJECT-DROP,no-resolve # 组合规则"
guard let logical = YamlRuleASTEngine.parseLine(logicalLine) else {
    print("FAIL: 无法解析逻辑规则")
    exit(1)
}
expect(logical.type == .and, "AND 类型被识别")
expect(logical.match == "((DOMAIN,example.com),(NETWORK,TCP))", "逻辑表达式中的逗号不被拆散")
expect(logical.action == .rejectDrop, "REJECT-DROP 动作被保留")
expect(logical.parameters == ["no-resolve"], "参数与备注分离")
expect(logical.note == "组合规则", "行尾注释读回为备注")

let serialized = YamlRuleASTEngine.serialize(node: logical)
expect(serialized == "- AND,((DOMAIN,example.com),(NETWORK,TCP)),REJECT-DROP,no-resolve # 组合规则",
       "逻辑规则往返一致：\(serialized)")
let reparsed = YamlRuleASTEngine.parseLine(serialized)
expect(reparsed?.match == logical.match && reparsed?.action == .rejectDrop
       && reparsed?.parameters == ["no-resolve"] && reparsed?.note == "组合规则",
       "逻辑规则二次解析一致")

let passNode = RuleNode(type: .or, match: "((DOMAIN,a.example),(DOMAIN,b.example))", action: .pass, sort: 0)
expect(YamlRuleASTEngine.serialize(node: passNode) == "- OR,((DOMAIN,a.example),(DOMAIN,b.example)),PASS",
       "OR + PASS 序列化")
let notNode = RuleNode(type: .not, match: "((DOMAIN,blocked.example))", action: .rejectDrop, sort: 0, parameters: ["src"])
expect(YamlRuleASTEngine.serialize(node: notNode) == "- NOT,((DOMAIN,blocked.example)),REJECT-DROP,src",
       "NOT + REJECT-DROP + src 参数序列化")

let noResolve = YamlRuleASTEngine.parseLine("- IP-CIDR,10.0.0.0/8,DIRECT,no-resolve")
expect(noResolve?.parameters == ["no-resolve"] && noResolve?.note == "no-resolve", "旧 no-resolve 参数仍被识别且兼容旧 note 镜像")
let legacyNote = YamlRuleASTEngine.parseLine("- DOMAIN,a.example,DIRECT,公司内网")
expect(legacyNote?.note == "公司内网" && legacyNote?.parameters == [], "旧第 4 字段备注兼容")

// MARK: - Opaque line anchors

let yaml = """
port: 7890
rules:
  # 证据注释
  - DOMAIN,a.example,PROXY
  - CUSTOM,foo,bar # 未知类型
  - AND,((DOMAIN,b.example),(NETWORK,TCP)),PROXY
  - DOMAIN,c.example,DIRECT
"""

let extraction = YamlRuleASTEngine.extractRulesDetailed(from: yaml)
expect(extraction.rules.count == 3, "可解析规则 3 条")
expect(extraction.opaque.count == 1, "未知规则进入 opaque 列表")
expect(extraction.opaque.first?.raw.contains("CUSTOM,foo,bar") == true, "opaque 保留原文")
expect(extraction.opaque.first?.anchorID == extraction.rules.first?.id, "opaque 锚定到前一条规则")
expect(YamlRuleASTEngine.extractRules(from: yaml).count == 3, "兼容 API 只返回可解析规则")

var edited = extraction.rules
edited.insert(RuleNode(type: .domain, match: "new.example", action: .proxy, sort: 0, proxyGroup: "PROXY"), at: 0)
let saved = try YamlRuleASTEngine.injectRulesPreservingComments(edited, into: yaml, loadedNodes: extraction.rules)
let lines = saved.components(separatedBy: "\n")
let opaqueIndex = lines.firstIndex { $0.contains("CUSTOM,foo,bar") } ?? -1
let aIndex = lines.firstIndex { $0.contains("DOMAIN,a.example") } ?? -1
let bIndex = lines.firstIndex { $0.contains("AND,((DOMAIN,b.example)") } ?? -1
let newIndex = lines.firstIndex { $0.contains("DOMAIN,new.example") } ?? -1
expect(newIndex >= 0 && newIndex < aIndex, "新增规则位于锚点之前")
expect(opaqueIndex == aIndex + 1, "未知行固定在 a.example 之后的原锚点")
expect(bIndex == opaqueIndex + 1, "未知行未漂移到 b.example 之后")
expect(lines[opaqueIndex] == "  - CUSTOM,foo,bar # 未知类型", "未知行逐字节保留")

// Deleting the anchor must not delete the opaque line or reorder it relative to
// the next surviving rule.
let withoutAnchor = extraction.rules.filter { $0.match != "a.example" }
let savedWithoutAnchor = try YamlRuleASTEngine.injectRulesPreservingComments(
    withoutAnchor, into: yaml, loadedNodes: extraction.rules)
expect(savedWithoutAnchor.contains("CUSTOM,foo,bar"), "删除锚点规则不会丢失未知行")
let lineOrder = savedWithoutAnchor.components(separatedBy: "\n")
let o2 = lineOrder.firstIndex { $0.contains("CUSTOM,foo,bar") } ?? -1
let b2 = lineOrder.firstIndex { $0.contains("AND,((DOMAIN,b.example)") } ?? -1
expect(o2 >= 0 && b2 == o2 + 1, "锚点删除后未知行仍位于紧邻原位置")

// MARK: - Rule diff preview

let r1 = RuleNode(id: UUID(), type: .domain, match: "a.example", action: .proxy, sort: 0, proxyGroup: "G")
let r2 = RuleNode(id: UUID(), type: .domain, match: "b.example", action: .direct, sort: 1)
let r3 = RuleNode(id: UUID(), type: .domain, match: "c.example", action: .reject, sort: 2)
var changed = [r1, r2, r3]
changed[1].action = .rejectDrop
changed.append(RuleNode(type: .domain, match: "d.example", action: .pass, sort: 3))
let diff = RuleDiff.diff(before: [r1, r2, r3], after: changed)
expect(diff.contains { $0.kind == .modified && $0.index == 1 }, "修改动作被 diff 识别")
expect(diff.contains { $0.kind == .added && $0.index == 3 }, "新增规则被 diff 识别")
expect(RuleDiff.summary(diff).contains("新增 1") && RuleDiff.summary(diff).contains("修改 1"),
       "diff 摘要包含新增与修改计数")
expect(RuleDiff.affectedRange(before: [r1, r2, r3], after: changed) == "第 2–4 条",
       "受影响区间为 1-based 连续范围")
let moved = [r2, r1, r3]
expect(RuleDiff.diff(before: [r1, r2, r3], after: moved).allSatisfy { $0.kind == .moved },
       "纯排序变化标记为 moved 而非 modified")
expect(RuleDiff.affectedRange(before: [r1, r2, r3], after: [r1, r2, r3]) == nil,
       "无变化不报告受影响区间")

// MARK: - Rule-provider enable/disable

let providerYAML = """
rules:
  - DOMAIN,keep.example,DIRECT
  - RULE-SET,ads,REJECT
  # 广告规则注释
  - RULE-SET,ads,DIRECT,no-resolve
  - RULE-SET,geo,PROXY
"""
let statsBefore = YamlRuleASTEngine.ruleSetRuleStats(name: "ads", in: providerYAML)
expect(statsBefore.enabled == 2 && statsBefore.disabled == 0, "规则集启用/停用计数")
let disabled = YamlRuleASTEngine.setRuleSetEnabled("ads", enabled: false, in: providerYAML)
expect(disabled != nil, "停用规则集返回新配置")
if let disabled {
    let statsAfter = YamlRuleASTEngine.ruleSetRuleStats(name: "ads", in: disabled)
    expect(statsAfter.enabled == 0 && statsAfter.disabled == 2, "两条 RULE-SET 规则均被禁用")
    expect(disabled.contains("# - RULE-SET,ads,REJECT") && disabled.contains("# - RULE-SET,ads,DIRECT,no-resolve"),
           "禁用规则以注释形式保留原文")
    expect(disabled.contains("  - RULE-SET,geo,PROXY"), "其他规则集不受影响")
    expect(disabled.contains("# 广告规则注释"), "规则间注释保留")
    let enabledAgain = YamlRuleASTEngine.setRuleSetEnabled("ads", enabled: true, in: disabled)
    let statsAgain = enabledAgain.map { YamlRuleASTEngine.ruleSetRuleStats(name: "ads", in: $0) }
    expect(statsAgain?.enabled == 2 && statsAgain?.disabled == 0, "重新启用恢复两条规则")
    expect(enabledAgain?.contains("  - RULE-SET,ads,REJECT") == true, "恢复后原规则可再次生效")
}
expect(YamlRuleASTEngine.setRuleSetEnabled("missing", enabled: false, in: providerYAML) == nil,
       "没有匹配规则时返回 nil")

print(failures == 0 ? "PASS \(assertions) 断言" : "FAIL \(failures)/\(assertions)")
fflush(stdout)
exit(failures == 0 ? 0 : 1)
