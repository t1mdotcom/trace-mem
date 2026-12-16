import Foundation
import Testing
@testable import TraceMem

private func tmpURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("trace-mem-history-\(UUID())/history.json")
}

private func entry(_ text: String, raw: String? = nil) -> HistoryEntry {
    HistoryEntry(date: Date(timeIntervalSince1970: 1_800_000_000), raw: raw ?? text, text: text, app: "Notizen")
}

@Test func historyKeepsNewestFirstAndDropsTheOldest() {
    var h = DictationHistory()
    for i in 1...(DictationHistory.defaultLimit + 3) { h.add(entry("t\(i)")) }
    #expect(h.entries.count == DictationHistory.defaultLimit)
    #expect(h.entries.first?.text == "t23")
    #expect(h.entries.last?.text == "t4")
    h.clear()
    #expect(h.entries.isEmpty)
}

@Test func historyCutsOverlongTexts() {
    var h = DictationHistory()
    let long = String(repeating: "ä", count: DictationHistory.maxChars + 10)
    h.add(entry(long, raw: long))
    #expect(h.entries[0].text.count == DictationHistory.maxChars)
    #expect(h.entries[0].raw.count == DictationHistory.maxChars)
    // a file with more entries than the limit (older version, hand-edited) is cut on load
    let many = (1...30).map { entry("x\($0)") }
    #expect(DictationHistory(many).entries.count == DictationHistory.defaultLimit)
}

@Test func historyFileRoundTripsWithOwnerOnlyPermissions() throws {
    let url = tmpURL()
    #expect(try HistoryStore.load(from: url).entries.isEmpty) // missing file → empty
    var h = DictationHistory()
    h.add(entry("Hallo Welt.", raw: "hallo welt"))
    try HistoryStore.save(h, to: url)
    #expect(try HistoryStore.load(from: url) == h)
    let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
}

/// A file that was readable by others before (copied in, older version) is replaced by a fresh 0600 file.
@Test func savingReplacesAWiderFileWith0600() throws {
    let url = tmpURL()
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    try HistoryStore.save(DictationHistory([entry("a")]), to: url)
    let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
    #expect(leftovers == ["history.json"]) // no temp files left behind
}

@Test func brokenOrHugeHistoryFileIsNotRead() throws {
    let url = tmpURL()
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("kaputt".utf8).write(to: url)
    #expect(throws: HistoryStore.Failure.unreadable) { try HistoryStore.load(from: url) }
    try Data(count: HistoryStore.maxFileBytes + 1).write(to: url)
    #expect(throws: HistoryStore.Failure.tooLarge) { try HistoryStore.load(from: url) }
}

@Test func deletingTheHistoryFileToleratesAMissingFile() throws {
    let url = tmpURL()
    try HistoryStore.save(DictationHistory([entry("a")]), to: url)
    try HistoryStore.delete(at: url)
    #expect(!FileManager.default.fileExists(atPath: url.path))
    try HistoryStore.delete(at: url)
}

/// A crash between creating the temp file and the rename leaves dictated text behind (review #7).
@Test func leftoverTempFilesGoAtLaunchAndWhenTheHistoryIsDeleted() throws {
    let url = tmpURL()
    let dir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    func leaveTemp() throws { try Data("diktat".utf8).write(to: dir.appendingPathComponent(".history.json.\(UUID()).tmp")) }
    try Data("keep".utf8).write(to: dir.appendingPathComponent("settings.json")) // neighbours stay

    try leaveTemp()
    _ = try HistoryStore.load(from: url) // launch
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["settings.json"])

    try HistoryStore.save(DictationHistory([entry("a")]), to: url)
    try leaveTemp()
    try HistoryStore.delete(at: url) // "Verlauf löschen" | switched off
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["settings.json"])
}

/// Time Machine must not keep dictations the user deleted; every save installs a new file (rename).
@Test func historyFileIsExcludedFromBackupAfterEverySave() throws {
    let url = tmpURL()
    for text in ["a", "b"] {
        try HistoryStore.save(DictationHistory([entry(text)]), to: url)
        #expect(try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }
}

/// Only clear failures skip ⌘V; apps with little Accessibility (Electron) still get the paste.
@Test func pasteIsSkippedOnlyWhenThereIsClearlyNoTarget() {
    #expect(PasteTarget.blocker(focusedElement: .value, focusedWindow: nil) == nil)
    #expect(PasteTarget.blocker(focusedElement: .failed, focusedWindow: nil) == nil)
    #expect(PasteTarget.blocker(focusedElement: .noValue, focusedWindow: .value) == nil)
    #expect(PasteTarget.blocker(focusedElement: .noValue, focusedWindow: .failed) == nil)
    #expect(PasteTarget.blocker(focusedElement: .noValue, focusedWindow: nil) == nil) // no frontmost app known
    #expect(PasteTarget.blocker(focusedElement: .noValue, focusedWindow: .noValue) == "Kein Textfeld aktiv")
    #expect(PasteTarget.blocker(focusedElement: .timeout, focusedWindow: nil) == "App reagiert nicht")
    #expect(PasteTarget.blocker(focusedElement: .noValue, focusedWindow: .timeout) == "App reagiert nicht")
}

/// Settings window "Anzahl": a smaller limit drops the oldest at once; loading keeps the configured number.
@Test func historyLimitCanChange() throws {
    var h = DictationHistory(limit: 50)
    for i in 1...30 { h.add(entry("t\(i)")) }
    #expect(h.entries.count == 30) // above the default 20
    h.setLimit(5)
    #expect(h.entries.map(\.text) == ["t30", "t29", "t28", "t27", "t26"])
    h.add(entry("t31"))
    #expect(h.entries.count == 5 && h.entries.first?.text == "t31")

    var big = DictationHistory(limit: 50)
    for i in 1...30 { big.add(entry("x\(i)")) }
    let url = tmpURL()
    try HistoryStore.save(big, to: url)
    #expect(try HistoryStore.load(from: url, limit: 50).entries.count == 30)
    #expect(try HistoryStore.load(from: url, limit: 10).entries.first?.text == "x30")
    #expect(try HistoryStore.load(from: url, limit: 10).entries.count == 10)
}
