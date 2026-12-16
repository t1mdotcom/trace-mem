import Foundation

/// One finished dictation in the menu "Letzte Diktate" (F6): kept so a failed paste never loses the text.
struct HistoryEntry: Codable, Equatable, Sendable, Identifiable {
    var id = UUID()
    var date: Date
    /// Recognized text before vocabulary and cleanup.
    var raw: String
    /// Text that was pasted (or put on the clipboard when pasting failed).
    var text: String
    /// Frontmost app at paste time, if known.
    var app: String?
    /// false: the paste was skipped (no text field, app not responding), the text went to the clipboard.
    var pasted = true
}

/// The newest dictations, newest first, bounded in count and per-entry size (I.history). Pure, tested.
struct DictationHistory: Equatable, Sendable {
    static let defaultLimit = 20
    /// Largest `Settings.historyLimit`; with `maxChars` it keeps `history.json` below `HistoryStore.maxFileBytes`.
    static let maxLimit = 50
    /// Longer texts are cut; keeps `history.json` small (≤ ~1 MB with 20 long dictations).
    static let maxChars = 8_000

    private(set) var entries: [HistoryEntry]
    /// Entries kept (`Settings.historyLimit`).
    private(set) var limit: Int

    init(_ entries: [HistoryEntry] = [], limit: Int = defaultLimit) {
        self.limit = limit
        self.entries = Array(entries.prefix(limit)).map(Self.capped)
    }

    mutating func add(_ entry: HistoryEntry) {
        entries.insert(Self.capped(entry), at: 0)
        trim()
    }

    /// A smaller limit drops the oldest entries right away.
    mutating func setLimit(_ limit: Int) {
        self.limit = limit
        trim()
    }

    private mutating func trim() {
        if entries.count > limit { entries.removeLast(entries.count - limit) }
    }

    mutating func clear() { entries = [] }

    func entry(_ id: HistoryEntry.ID) -> HistoryEntry? { entries.first { $0.id == id } }

    private static func capped(_ e: HistoryEntry) -> HistoryEntry {
        var e = e
        if e.raw.count > maxChars { e.raw = String(e.raw.prefix(maxChars)) }
        if e.text.count > maxChars { e.text = String(e.text.prefix(maxChars)) }
        return e
    }
}

/// `history.json` next to the settings: owner read/write only (0600), written atomically, never logged (V25, V35).
enum HistoryStore {
    static let url = Settings.directory.appendingPathComponent("history.json")
    /// A file larger than this is not read (corrupt or not ours). 50 entries × 2 × 8000 chars of 4-byte UTF-8 ≈ 3.2 MB.
    static let maxFileBytes = 4_000_000

    enum Failure: Error, Equatable, LocalizedError {
        case tooLarge, unreadable
        var errorDescription: String? {
            switch self {
            case .tooLarge: "Datei zu groß"
            case .unreadable: "Datei beschädigt"
            }
        }
    }

    private struct File: Codable {
        var version = 1
        var entries: [HistoryEntry]
    }

    /// Missing file → empty. Removes temp files a crash during `save` left behind first. Keeps the newest `limit`.
    static func load(from url: URL = HistoryStore.url, limit: Int = DictationHistory.defaultLimit) throws -> DictationHistory {
        removeLeftovers(of: url)
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) }
        catch let e as CocoaError where e.code == .fileReadNoSuchFile || e.code == .fileNoSuchFile { return DictationHistory(limit: limit) }
        defer { try? handle.close() }
        guard try handle.seekToEnd() <= UInt64(maxFileBytes) else { throw Failure.tooLarge }
        try handle.seek(toOffset: 0)
        let data = try handle.readToEnd() ?? Data()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file = try? decoder.decode(File.self, from: data) else { throw Failure.unreadable }
        return DictationHistory(file.entries, limit: limit)
    }

    /// Writes a fresh 0600 file next to the target and renames it over the old one, so the content is never
    /// readable by others, not even for a moment, and a crash leaves either the old or the new file. The file is
    /// excluded from Time Machine; the flag is set on the temp file, so it is on the inode the rename installs.
    static func save(_ history: DictationHistory, to url: URL = HistoryStore.url) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(File(entries: history.entries))
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var tmp = dir.appendingPathComponent("\(tempPrefix(of: url))\(UUID().uuidString).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try tmp.setResourceValues(values)
            guard rename(tmp.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    /// Missing file is fine. Temp files of an interrupted `save` go too.
    static func delete(at url: URL = HistoryStore.url) throws {
        removeLeftovers(of: url)
        do { try FileManager.default.removeItem(at: url) }
        catch let e as CocoaError where e.code == .fileNoSuchFile {}
    }

    private static func tempPrefix(of url: URL) -> String { ".\(url.lastPathComponent)." }

    /// `.history.json.<uuid>.tmp` from a crash between create and rename (they hold dictated text).
    private static func removeLeftovers(of url: URL) {
        let dir = url.deletingLastPathComponent()
        let prefix = tempPrefix(of: url)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return } // no folder yet
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".tmp") {
            do { try FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
            catch { Diag.error("history: leftover temp file not removed: \(error.localizedDescription)") }
        }
    }
}
