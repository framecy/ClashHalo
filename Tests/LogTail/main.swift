import Foundation

var failures = 0
func expect(_ cond: Bool, _ what: String) {
    if !cond { failures += 1; print("  ✗ FAIL: \(what)") } else { print("  ✓ \(what)") }
}

let path = NSTemporaryDirectory() + "logtail-\(UUID().uuidString).log"
defer { try? FileManager.default.removeItem(atPath: path) }
func write(_ text: String) { try! Data(text.utf8).write(to: URL(fileURLWithPath: path)) }

write((1...10).map { "line \($0)" }.joined(separator: "\n") + "\n")
expect(LogTail.lines(of: path, count: 3) == ["line 8", "line 9", "line 10"], "取最后三行")
expect(LogTail.lines(of: path, count: 99).count == 10, "行数不足时全部返回")
expect(LogTail.lines(of: path, count: 0).isEmpty, "请求 0 行返回空")
expect(LogTail.lines(of: path + ".missing", count: 5).isEmpty, "文件不存在返回空")

write((1...10_000).map { "内核日志第 \($0) 行" }.joined(separator: "\n"))
let bounded = LogTail.lines(of: path, count: 9_999, maxBytes: 1_000)
expect(bounded.last == "内核日志第 10000 行", "大文件仍能读到最后一行")
expect(bounded.count < 100, "只读取末尾，不读整份文件")
expect(bounded.allSatisfy { $0.hasPrefix("内核日志第") }, "从汉字中间读起时丢弃半截行")

write("")
expect(LogTail.lines(of: path, count: 5).isEmpty, "空文件返回空")

print(failures == 0 ? "全部通过" : "\(failures) 项失败")
exit(failures == 0 ? 0 : 1)
