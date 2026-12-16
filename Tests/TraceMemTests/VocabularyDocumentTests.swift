import Foundation
import Testing
@testable import TraceMem

// V40: the settings window edits vocabulary.txt without changing anything it did not touch.

private let file = """
# Projekt
Kubernetes
Nordlicht:Nord Licht ,  Nortlicht

# Namen
OAuth
"""

@Test func untouchedDocumentWritesTheSameBytes() {
    for text in [file, file + "\n", "a\r\nb: c\r\n", "", "# nur Kommentar\n"] {
        #expect(VocabularyDocument(parsing: text).text == text)
    }
    let doc = VocabularyDocument(parsing: file)
    #expect(doc.entries.map(\.term) == ["Kubernetes", "Nordlicht", "OAuth"])
    #expect(doc.entries[1].variants == ["Nord Licht", "Nortlicht"])
    #expect(doc.entries == Vocabulary(parsing: file).entries) // same reading as the dictation path
}

@Test func addGoesAfterTheLastEntryAndReadsBack() {
    var doc = VocabularyDocument(parsing: file + "\n")
    doc.add(.init(term: "TypeScript", variants: ["Type Script"]))
    #expect(doc.text == file + "\nTypeScript: Type Script\n")
    #expect(Vocabulary(parsing: doc.text).entries.last == .init(term: "TypeScript", variants: ["Type Script"]))

    var fresh = VocabularyDocument.newFile // no file yet: template header first, then the entry
    fresh.add(.init(term: "Kubernetes"))
    #expect(fresh.text == Vocabulary.template + "Kubernetes\n")
    #expect(Vocabulary(parsing: fresh.text).terms == ["Kubernetes"])
}

@Test func editRemoveAndMoveKeepCommentsInPlace() {
    var doc = VocabularyDocument(parsing: file)
    doc.replace(at: 1, with: .init(term: "Nordlicht", variants: ["Nord Licht", "Nortlicht"]))
    #expect(doc.text == file) // same entry → original spelling of the line kept
    doc.replace(at: 1, with: .init(term: "Nordlicht", variants: ["Nordlich"]))
    #expect(doc.text.contains("\nNordlicht: Nordlich\n"))

    doc.move(fromOffsets: [2], toOffset: 0) // OAuth to the top
    #expect(doc.entries.map(\.term) == ["OAuth", "Kubernetes", "Nordlicht"])
    #expect(doc.text == "# Projekt\nOAuth\nKubernetes\n\n# Namen\nNordlicht: Nordlich")

    doc.remove(atOffsets: [0, 2])
    #expect(doc.text == "# Projekt\nKubernetes\n\n# Namen")
}

@Test func moveFollowsSwiftUIOnMoveOffsets() {
    var doc = VocabularyDocument(parsing: "A\nB\nC\nD")
    doc.move(fromOffsets: [0], toOffset: 3) // drop A between C and D
    #expect(doc.entries.map(\.term) == ["B", "C", "A", "D"])
    doc.move(fromOffsets: [1, 3], toOffset: 0)
    #expect(doc.entries.map(\.term) == ["C", "D", "B", "A"])
}

@Test func sortIsGermanAndIgnoresCase() {
    var doc = VocabularyDocument(parsing: "# Kopf\nzebra\nÄpfel\nApfel\nOAuth\n")
    doc.sortAlphabetically()
    #expect(doc.text == "# Kopf\nApfel\nÄpfel\nOAuth\nzebra\n")
}

@Test func entriesThatWouldBreakTheFileAreRefused() {
    let doc = VocabularyDocument(parsing: file)
    #expect(doc.validated(term: "  ", variants: "") == .failure(.emptyTerm))
    #expect(doc.validated(term: "#tag", variants: "") == .failure(.comment))
    #expect(doc.validated(term: "a:b", variants: "") == .failure(.colon))
    #expect(doc.validated(term: "neu", variants: "x\ny") == .failure(.lineBreak))
    #expect(doc.validated(term: "oauth", variants: "") == .failure(.duplicate))
    #expect(doc.validated(term: "OAuth", variants: "O Auth", except: 2) == .success(.init(term: "OAuth", variants: ["O Auth"])))
    #expect(doc.validated(term: " Swift UI ", variants: " Swifty ,, ") == .success(.init(term: "Swift UI", variants: ["Swifty"])))
}

// MARK: file

private func tmpDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("trace-mem-vocab-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Test func fileIsWrittenOnlyIfUnchangedSinceRead() throws {
    let url = try tmpDir().appendingPathComponent("vocabulary.txt")
    let missing = try VocabularyFile.load(from: url)
    #expect(missing == VocabularyFile(text: "", modified: nil))
    let created = try VocabularyFile.save("Kubernetes\n", replacing: missing, at: url)
    #expect(try String(contentsOf: url, encoding: .utf8) == "Kubernetes\n")

    try "Kubernetes\nNordlicht\n".write(to: url, atomically: true, encoding: .utf8) // text editor meanwhile
    #expect(throws: VocabularyFileError.changedOnDisk) { try VocabularyFile.save("OAuth\n", replacing: created, at: url) }
    #expect(try String(contentsOf: url, encoding: .utf8) == "Kubernetes\nNordlicht\n")

    // created by someone else after the window saw no file
    #expect(throws: VocabularyFileError.changedOnDisk) { try VocabularyFile.save("OAuth\n", replacing: missing, at: url) }
    let reread = try VocabularyFile.load(from: url)
    #expect(reread.modified != nil)
    _ = try VocabularyFile.save("OAuth\n", replacing: reread, at: url)
    #expect(try String(contentsOf: url, encoding: .utf8) == "OAuth\n")
}

@Test func symlinkedFileStaysALink() throws {
    let dir = try tmpDir()
    let real = dir.appendingPathComponent("dotfiles-vocabulary.txt")
    let link = dir.appendingPathComponent("vocabulary.txt")
    try "A\n".write(to: real, atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    _ = try VocabularyFile.save("A\nB\n", replacing: try VocabularyFile.load(from: link), at: link)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == real.path)
    #expect(try String(contentsOf: real, encoding: .utf8) == "A\nB\n")
}

@Test func unreadableFileThrows() throws {
    let url = try tmpDir().appendingPathComponent("vocabulary.txt")
    try Data([0xC3, 0x28, 0x0A]).write(to: url) // not UTF-8
    #expect(throws: (any Error).self) { try VocabularyFile.load(from: url) }
}
