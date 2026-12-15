import Foundation
import os

/// Unified log + plain file (~/Library/Logs/trace-mem.log) so users can attach it to bug reports.
/// V25: callers never pass transcript or dictation text, only lengths, timings, states.
enum Diag {
    static let fileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/trace-mem.log")
    /// Above this size the file moves to `trace-mem.log.1` (previous `.1` is dropped).
    static let maxBytes: UInt64 = 1_000_000
    private static let osLog = Logger(subsystem: "dev.theinemann.trace-mem", category: "diag")
    private static let queue = DispatchQueue(label: "trace-mem.diag")
    private static let stamp: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; return f }()

    static func log(_ message: String, level: OSLogType = .default) {
        osLog.log(level: level, "\(message, privacy: .public)")
        let line = "\(stamp.string(from: Date())) [\(level == .error ? "ERROR" : "INFO")] \(message)\n"
        queue.async { append(line, to: fileURL, maxBytes: maxBytes) }
    }

    static func error(_ message: String) { log(message, level: .error) }

    /// Appends `line`; rotates first when the file would grow beyond `maxBytes`.
    static func append(_ line: String, to url: URL, maxBytes: UInt64) {
        let data = Data(line.utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            let size = (try? h.seekToEnd()) ?? 0
            if size > 0, size + UInt64(data.count) > maxBytes {
                try? h.close()
                rotate(url)
            } else {
                defer { try? h.close() }
                try? h.write(contentsOf: data)
                return
            }
        }
        try? data.write(to: url, options: .atomic)
    }

    private static func rotate(_ url: URL) {
        let old = url.appendingPathExtension("1")
        let fm = FileManager.default
        try? fm.removeItem(at: old)
        try? fm.moveItem(at: url, to: old)
    }
}
