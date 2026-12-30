import Foundation

/// 只读日志文件的末尾。内核日志没有大小上限，整份读进内存会让一次报错
/// 卡住界面并顶高内存。
enum LogTail {
    static func lines(of path: String, count: Int, maxBytes: UInt64 = 256 * 1024) -> [String] {
        guard count > 0, let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > maxBytes ? size - maxBytes : 0
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.read(upToCount: Int(maxBytes)) else { return [] }
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: .newlines)
        // 从中间读起时，第一行多半是半截。
        if start > 0 { lines.removeFirst() }
        return Array(lines.filter { !$0.isEmpty }.suffix(count))
    }
}
