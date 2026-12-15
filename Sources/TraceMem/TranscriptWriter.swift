import Foundation

/// Collects timestamped segments from several sources, writes them chronologically (V10)
/// and incrementally (V9) to a Markdown file.
struct TranscriptWriter {
    struct Segment: Equatable, Sendable {
        var start: TimeInterval // seconds since session start
        var speaker: String
        var text: String
    }

    let url: URL
    let started: Date
    let timeZone: TimeZone
    /// Segments arriving later than this many seconds after the newest one are assumed not to reorder anything.
    var reorderWindow: TimeInterval = 10
    /// A hold older than this (vs the newest segment) no longer stops writing: V9 beats order.
    var maxHold: TimeInterval = 120

    private(set) var written: [Segment] = []
    private var pending: [Segment] = []
    private var newest: TimeInterval = -.infinity
    /// Speakers with a turn in progress (volatile result) and where it started: nothing after that is written yet.
    private var holds: [String: TimeInterval] = [:]

    /// Frontmatter times use this zone with its offset, like the file name (F13).
    init(url: URL, started: Date = Date(), timeZone: TimeZone = .current) throws {
        self.url = url
        self.started = started
        self.timeZone = timeZone
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // V23: ⊥ overwrite an existing transcript
        try Data(Self.header(start: started, end: nil, timeZone: timeZone).utf8).write(to: url, options: .withoutOverwriting)
    }

    mutating func add(_ s: Segment) throws {
        holds[s.speaker] = nil // final result: this speaker's turn so far is complete
        if !s.text.trimmingCharacters(in: .whitespaces).isEmpty {
            pending.append(s)
            newest = max(newest, s.start)
        }
        try flush(upTo: limit)
    }

    /// `speaker` is mid-turn since `start` (volatile result), nil = turn ended. Lines from `start` on stay pending,
    /// so a long turn that finalizes late still lands before later lines of the other speaker (V10, V31).
    mutating func hold(_ speaker: String, from start: TimeInterval?) throws {
        holds[speaker] = start
        if start == nil { try flush(upTo: limit) }
    }

    private var limit: TimeInterval {
        let open = holds.values.filter { $0 >= newest - maxHold }.min() ?? .infinity
        return min(newest - reorderWindow, open - 0.001)
    }

    /// Flushes everything and rewrites the file with end/duration + optional summary. The rewrite is sorted by start
    /// (stable), so lines that came too late for the incremental file still end up in time order (V10, V31).
    mutating func finish(summary: String?, ended: Date = Date()) throws {
        try flush(upTo: .infinity)
        written = written.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element)
        var out = Self.header(start: started, end: ended, timeZone: timeZone)
        out += Self.body(written)
        if let summary, !summary.isEmpty { out += "\n## Zusammenfassung\n\n\(summary)\n" }
        try out.write(to: url, atomically: true, encoding: .utf8)
    }

    private mutating func flush(upTo limit: TimeInterval) throws {
        let ready = pending.filter { $0.start <= limit }.sorted { $0.start < $1.start }
        guard !ready.isEmpty else { return }
        pending.removeAll { $0.start <= limit }
        written += ready
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        try h.seekToEnd()
        try h.write(contentsOf: Data(Self.body(ready, after: written.dropLast(ready.count).last).utf8))
    }

    static func line(_ s: Segment) -> String { "[\(stamp(s.start))] \(s.speaker): \(s.text)" }

    /// One line per segment; a blank line before each change of speaker, so every turn is its own paragraph (F13).
    /// `previous` = last line already in the file. Line grammar unchanged, so old files read the same (V33).
    static func body(_ segments: [Segment], after previous: Segment? = nil) -> String {
        var out = ""
        var last = previous
        for s in segments {
            if let last, last.speaker != s.speaker { out += "\n" }
            out += line(s) + "\n"
            last = s
        }
        return out
    }

    static func stamp(_ t: TimeInterval) -> String {
        let x = max(0, Int(t.rounded()))
        return String(format: "%02d:%02d:%02d", x / 3600, x / 60 % 60, x % 60)
    }

    /// ISO 8601 in local time with offset (`2026-12-15T18:35:28+01:00`), same clock as the file name (F13).
    private static func header(start: Date, end: Date?, timeZone: TimeZone) -> String {
        let iso = ISO8601DateFormatter()
        iso.timeZone = timeZone
        var h = "---\nstart: \(iso.string(from: start))\n"
        if let end {
            h += "end: \(iso.string(from: end))\nduration: \(stamp(end.timeIntervalSince(start)))\n"
        }
        return h + "---\n\n"
    }

    /// `~/Documents/trace-mem`.
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("trace-mem")
    }

    /// V23: `<yyyy-MM-dd_HH-mm>.md` in `timeZone`; taken by a meeting in the same minute → `_2`, `_3`, …
    static func defaultURL(for date: Date = Date(), in dir: URL? = nil, timeZone: TimeZone = .current) -> URL {
        let base = dir ?? defaultDirectory
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd_HH-mm"
        let stem = f.string(from: date)
        var url = base.appendingPathComponent(stem + ".md")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = base.appendingPathComponent("\(stem)_\(n).md")
            n += 1
        }
        return url
    }
}
