import Foundation

/// `vocabulary.txt` as the settings window edits it (I.vocabulary editor, V40). Only entry lines change: comments,
/// blank lines and untouched entries keep their exact text and position, so the file stays the format a text editor
/// shows. Moving entries permutes them over the existing entry lines. Pure, tested.
struct VocabularyDocument: Equatable, Sendable {
    private enum Line: Equatable, Sendable {
        /// Comment, blank line or anything without a term; written back as is.
        case other(String)
        /// `raw` is the line as read, or the formatted entry once edited.
        case entry(Vocabulary.Entry, raw: String)
    }

    private var lines: [Line]

    /// Lines split at "\n" only, so joining them again gives the same bytes (CRLF and a missing final newline kept).
    init(parsing text: String) {
        lines = text.components(separatedBy: "\n").map { line in
            Vocabulary.entry(line: line).map { .entry($0, raw: line) } ?? .other(line)
        }
    }

    /// No file yet: the first save writes the template header followed by the entries.
    static let newFile = VocabularyDocument(parsing: Vocabulary.template)

    var text: String {
        lines.map { line in
            switch line {
            case .other(let s): s
            case .entry(_, let raw): raw
            }
        }.joined(separator: "\n")
    }

    var entries: [Vocabulary.Entry] {
        lines.compactMap { if case .entry(let e, _) = $0 { e } else { nil } }
    }

    /// Line index of each entry, in entry order.
    private var slots: [Int] {
        lines.indices.filter { if case .entry = lines[$0] { true } else { false } }
    }

    /// `term` or `term: variant, variant`, the form `Vocabulary(parsing:)` reads back to the same entry.
    static func line(for entry: Vocabulary.Entry) -> String {
        entry.variants.isEmpty ? entry.term : "\(entry.term): \(entry.variants.joined(separator: ", "))"
    }

    /// Entry from the two text fields of the editor, or the reason it cannot be written to the file.
    /// `except` = index of the entry being edited (its own term is no duplicate).
    func validated(term: String, variants: String, except: Int? = nil) -> Result<Vocabulary.Entry, EntryError> {
        let term = term.trimmingCharacters(in: .whitespaces)
        let parts = variants.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !term.isEmpty else { return .failure(.emptyTerm) }
        guard !term.hasPrefix("#") else { return .failure(.comment) }
        guard !term.contains(":") else { return .failure(.colon) }
        guard !(term + variants).contains(where: \.isNewline) else { return .failure(.lineBreak) }
        let key = term.lowercased()
        for (i, e) in entries.enumerated() where i != except && e.term.lowercased() == key {
            return .failure(.duplicate)
        }
        return .success(Vocabulary.Entry(term: term, variants: parts))
    }

    enum EntryError: Error, Equatable, CustomStringConvertible {
        case emptyTerm, comment, colon, lineBreak, duplicate
        var description: String {
            switch self {
            case .emptyTerm: "Begriff fehlt"
            case .comment: "Ein Begriff darf nicht mit # beginnen"
            case .colon: "Der Begriff darf keinen Doppelpunkt enthalten"
            case .lineBreak: "Kein Zeilenumbruch erlaubt"
            case .duplicate: "Begriff steht schon im Wörterbuch"
            }
        }
    }

    /// New entry after the last entry line (before a trailing blank line), or at the end.
    mutating func add(_ entry: Vocabulary.Entry) {
        let new = Line.entry(entry, raw: Self.line(for: entry))
        if let last = slots.last {
            lines.insert(new, at: last + 1)
        } else if let end = lines.lastIndex(where: { $0 != .other("") }) {
            lines.insert(new, at: end + 1)
        } else {
            lines.insert(new, at: 0)
        }
    }

    mutating func replace(at index: Int, with entry: Vocabulary.Entry) {
        let slot = slots[index]
        if case .entry(let old, _) = lines[slot], old == entry { return } // unchanged: keep the original line
        lines[slot] = .entry(entry, raw: Self.line(for: entry))
    }

    mutating func remove(atOffsets offsets: IndexSet) {
        let slots = slots
        for i in offsets.sorted(by: >) { lines.remove(at: slots[i]) }
    }

    /// Same semantics as SwiftUI `onMove` (`toOffset` counted before the move).
    mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        var items = entryLines
        let moving = source.sorted().map { items[$0] }
        let before = source.filter { $0 < destination }.count
        for i in source.sorted(by: >) { items.remove(at: i) }
        items.insert(contentsOf: moving, at: destination - before)
        entryLines = items
    }

    /// A → Z, ignoring case; German collation puts Ä next to A.
    mutating func sortAlphabetically() {
        let german = Locale(identifier: "de_DE")
        entryLines = entryLines.sorted { a, b in
            guard case .entry(let x, _) = a, case .entry(let y, _) = b else { return false }
            return x.term.compare(y.term, options: .caseInsensitive, locale: german) == .orderedAscending
        }
    }

    /// Entry lines in order; setting writes them back into the same line positions.
    private var entryLines: [Line] {
        get { slots.map { lines[$0] } }
        set { for (slot, line) in zip(slots, newValue) { lines[slot] = line } }
    }
}

/// `vocabulary.txt` as read; `modified` nil = no file yet.
struct VocabularyFile: Equatable, Sendable {
    var text: String
    var modified: Date?
}

enum VocabularyFileError: Error, Equatable, LocalizedError {
    /// The file changed (text editor, sync) since the window read it; nothing was written (V40).
    case changedOnDisk
    var errorDescription: String? { "Datei wurde außerhalb geändert" }
}

extension VocabularyFile {
    /// Missing file → empty text, `modified` nil. Unreadable (not UTF-8, no permission) → throws (V18).
    static func load(from url: URL = Vocabulary.url) throws -> VocabularyFile {
        guard let text = try currentText(at: url) else { return VocabularyFile(text: "", modified: nil) }
        return VocabularyFile(text: text, modified: modificationDate(url) ?? .distantPast)
    }

    /// V40: writes only if the file still holds what the window read (missing stays missing), so an edit made in a
    /// text editor meanwhile is never overwritten. A symlinked file is written through the link.
    static func save(_ text: String, replacing loaded: VocabularyFile, at url: URL = Vocabulary.url) throws -> VocabularyFile {
        let target = url.resolvingSymlinksInPath()
        guard try currentText(at: target) == (loaded.modified == nil ? nil : loaded.text) else {
            throw VocabularyFileError.changedOnDisk
        }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: target, atomically: true, encoding: .utf8)
        return VocabularyFile(text: text, modified: modificationDate(target) ?? Date())
    }

    private static func currentText(at url: URL) throws -> String? {
        do { return try String(contentsOf: url, encoding: .utf8) }
        catch let e as CocoaError where e.code == .fileReadNoSuchFile || e.code == .fileNoSuchFile { return nil }
    }

    private static func modificationDate(_ url: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }
}
