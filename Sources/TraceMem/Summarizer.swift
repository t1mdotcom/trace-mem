import Foundation

/// Where a meeting summary stands (F10), shown in the meeting panel.
enum SummaryProgress: Equatable, Sendable {
    /// One request for the whole transcript.
    case whole
    /// Map step: part `index` (1-based) of `count` transcript chunks.
    case part(Int, of: Int)
    /// Reduce step: partial summaries are merged.
    case merging
}

/// Summary prompts in the meeting language (F10): German and English written out, other languages get the English
/// prompt with "Write in <language>". "Ich"/"Andere" are the speaker labels of the file in every language.
struct SummaryPrompts: Equatable, Sendable {
    let language: String

    /// `languageCode` of the meeting locale ("de", "en", "fr", …); nil → German.
    init(languageCode: String?) { language = languageCode ?? "de" }

    private var german: Bool { language == "de" }

    private var outputLanguage: String {
        if german { return "" }
        if language == "en" { return "Write in English." }
        let name = Locale(identifier: "en").localizedString(forLanguageCode: language) ?? language
        return "Write in \(name)."
    }

    /// Final summary of a transcript (`fromParts` false) or of ordered partial summaries.
    func final(fromParts: Bool) -> String {
        if german {
            let input = fromParts
                ? "Du erhältst Teil-Zusammenfassungen eines Meetings in zeitlicher Reihenfolge."
                : "Du fasst ein Meeting-Transkript zusammen. Sprecher \"Ich\" ist der Nutzer, \"Andere\" sind Gesprächspartner."
            return """
            \(input)
            Gib auf Deutsch aus: 3-7 Stichpunkte zu Themen und Entscheidungen, danach eine Liste "Offene Punkte / To-dos".
            Nur Inhalte aus dem Text, nichts erfinden. Antworte nur mit Markdown, ohne Einleitung.
            """
        }
        let input = fromParts
            ? "You get partial summaries of one meeting in chronological order."
            : "You summarize a meeting transcript. Speaker \"Ich\" is the user, \"Andere\" are the other participants."
        return """
        \(input)
        Output: 3-7 bullet points on topics and decisions, then a list "Open items / To-dos". \(outputLanguage)
        Only content from the text, invent nothing. Reply only with Markdown, no introduction.
        """
    }

    /// Map step for transcript chunk `index` of `count`.
    func part(_ index: Int, of count: Int) -> String {
        if german {
            return """
            Du erhältst Teil \(index) von \(count) eines Meeting-Transkripts. Sprecher "Ich" ist der Nutzer, "Andere" sind Gesprächspartner.
            Notiere knapp als Stichpunkte: Themen, Entscheidungen, To-dos (mit Sprecher, wenn erkennbar). Auf Deutsch.
            Nur Inhalte aus dem Text, nichts erfinden. Antworte nur mit Stichpunkten.
            """
        }
        return """
        You get part \(index) of \(count) of a meeting transcript. Speaker "Ich" is the user, "Andere" are the other participants.
        Note briefly as bullet points: topics, decisions, to-dos (with speaker if clear). \(outputLanguage)
        Only content from the text, invent nothing. Reply only with bullet points.
        """
    }

    /// Intermediate reduce step: partial notes that together are still too long for one request.
    var merge: String {
        if german {
            return """
            Du erhältst Teil-Notizen eines Meetings in zeitlicher Reihenfolge. Fasse sie zu einer kürzeren Stichpunktliste zusammen.
            Entscheidungen und To-dos vollständig behalten. Auf Deutsch. Nur Stichpunkte, nichts erfinden.
            """
        }
        return """
        You get partial notes of one meeting in chronological order. Condense them into a shorter bullet list.
        Keep every decision and to-do. \(outputLanguage) Only bullet points, invent nothing.
        """
    }

    func label(_ index: Int) -> String { german ? "Teil \(index)" : "Part \(index)" }
}

/// Splits a transcript into chunks of at most `maxChars`, at line ends (a line longer than that at word ends).
/// Order and text are kept: joining the chunks with "\n" gives the transcript back (minus split points). Pure, tested.
enum TranscriptChunker {
    static func chunks(_ text: String, maxChars: Int) -> [String] {
        precondition(maxChars > 0)
        guard text.count > maxChars else { return text.isEmpty ? [] : [text] }
        var chunks: [String] = []
        var current = ""
        func flush() {
            if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { chunks.append(current) }
            current = ""
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            for piece in pieces(of: String(line), maxChars: maxChars) {
                let joined = current.isEmpty ? piece.count : current.count + 1 + piece.count
                if joined > maxChars { flush() }
                current = current.isEmpty ? piece : current + "\n" + piece
            }
        }
        flush()
        return chunks
    }

    /// A line that fits as is, else cut at spaces (a single overlong word at `maxChars`).
    private static func pieces(of line: String, maxChars: Int) -> [String] {
        guard line.count > maxChars else { return [line] }
        var out: [String] = []
        var rest = Substring(line)
        while rest.count > maxChars {
            let window = rest.prefix(maxChars)
            let cut = window.lastIndex(of: " ").map { rest.index(after: $0) } ?? window.endIndex
            out.append(String(rest[..<cut]).trimmingCharacters(in: .whitespaces))
            rest = rest[cut...]
        }
        if !rest.isEmpty { out.append(String(rest)) }
        return out
    }
}

/// Time budget of a whole summary (all parts and merges): `perPart` × parts, at least `floor`, at most `cap`. A fixed
/// limit cut very long meetings on the slow on-device model every time, and "Wiederholen" ran into the same wall.
struct SummaryTimeLimit: Equatable, Sendable {
    var floor: Duration
    var perPart: Duration = .zero
    var cap: Duration

    static func fixed(_ limit: Duration) -> SummaryTimeLimit { SummaryTimeLimit(floor: limit, cap: limit) }

    func limit(parts: Int) -> Duration { min(cap, max(floor, perPart * parts)) }
}

/// Map-reduce summary for models with a small context (F10, Apple on-device ~4k tokens): a transcript that fits is
/// one request; otherwise each chunk is summarized in order (map), then the partial summaries are merged (reduce),
/// in rounds while they are still too long together. Pure apart from `generate`, tested.
struct MapReduceSummarizer: Sendable {
    /// Largest input per request, in characters.
    var maxChars: Int
    var prompts: SummaryPrompts
    /// Longest the whole run may take, from the number of parts → `Cleanup.Failure.totalTimeout`; nil = no limit.
    var totalLimit: SummaryTimeLimit?

    /// `generate(instructions, input)` runs one model request; `Cleanup.Failure.tooLong` from it makes the input
    /// split in half and retried (the char budget is an estimate of the token budget). Cancelling the calling task
    /// cancels the running request.
    func run(_ transcript: String,
             progress: @escaping @Sendable (SummaryProgress) async -> Void,
             generate: @escaping @Sendable (String, String) async throws -> String) async throws -> String {
        let chunks = TranscriptChunker.chunks(transcript, maxChars: maxChars)
        guard let totalLimit else { return try await runParts(transcript, chunks, progress: progress, generate: generate) }
        let limit = totalLimit.limit(parts: chunks.count)
        return try await Cleanup.withTimeout(limit, error: .totalTimeout(minutes: Int(limit.components.seconds / 60))) {
            try await runParts(transcript, chunks, progress: progress, generate: generate)
        }
    }

    /// `chunks` = `transcript` split at `maxChars`.
    private func runParts(_ transcript: String, _ chunks: [String],
                          progress: @Sendable (SummaryProgress) async -> Void,
                          generate: @Sendable (String, String) async throws -> String) async throws -> String {
        if chunks.count <= 1 {
            await progress(.whole)
            do { return try await generate(prompts.final(fromParts: false), transcript) }
            catch Cleanup.Failure.tooLong where maxChars > 1 { // estimate was too generous: go the long way
                let smaller = MapReduceSummarizer(maxChars: max(1, min(maxChars, transcript.count) / 2), prompts: prompts)
                return try await smaller.runParts(transcript, TranscriptChunker.chunks(transcript, maxChars: smaller.maxChars),
                                                  progress: progress, generate: generate)
            }
        }
        var partials: [String] = []
        for (i, chunk) in chunks.enumerated() {
            await progress(.part(i + 1, of: chunks.count))
            let notes = try await summarizePart(chunk, index: i + 1, count: chunks.count, generate: generate)
            if !notes.isEmpty { partials.append(notes) }
        }
        guard !partials.isEmpty else { throw Cleanup.Failure.implausible }
        await progress(.merging)
        return try await reduce(partials, limit: maxChars, generate: generate)
    }

    private func summarizePart(_ chunk: String, index: Int, count: Int,
                               generate: @Sendable (String, String) async throws -> String) async throws -> String {
        do { return try await generate(prompts.part(index, of: count), chunk).trimmingCharacters(in: .whitespacesAndNewlines) }
        catch Cleanup.Failure.tooLong where chunk.count > 1 {
            var notes: [String] = []
            for half in TranscriptChunker.chunks(chunk, maxChars: max(1, chunk.count / 2 + 1)) {
                let n = try await summarizePart(half, index: index, count: count, generate: generate)
                if !n.isEmpty { notes.append(n) }
            }
            return notes.joined(separator: "\n")
        }
    }

    /// Joins ordered notes as "Teil 1 … Teil n"; one final request if that fits, else merge groups of ≥ 2 notes
    /// first (each note cut to half the budget so two always fit → every round shrinks).
    private func reduce(_ notes: [String], limit: Int,
                        generate: @Sendable (String, String) async throws -> String) async throws -> String {
        let joined = labeled(notes)
        if joined.count <= limit || notes.count == 1 {
            do { return try await generate(prompts.final(fromParts: true), joined) }
            catch Cleanup.Failure.tooLong where limit > 1 && notes.count > 1 {
                return try await reduce(notes, limit: limit / 2, generate: generate)
            }
        }
        let half = max(1, limit / 2 - 16) // room for the label
        let cut = notes.map { $0.count > half ? String($0.prefix(half)) : $0 }
        var groups: [[String]] = [[]]
        for note in cut {
            if !groups[groups.count - 1].isEmpty, labeled(groups[groups.count - 1] + [note]).count > limit, groups[groups.count - 1].count >= 2 {
                groups.append([])
            }
            groups[groups.count - 1].append(note)
        }
        var merged: [String] = []
        for group in groups {
            if group.count == 1 { merged.append(group[0]); continue }
            let m = try await generate(prompts.merge, labeled(group)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !m.isEmpty { merged.append(m) }
        }
        guard !merged.isEmpty else { throw Cleanup.Failure.implausible }
        return try await reduce(merged, limit: limit, generate: generate)
    }

    private func labeled(_ notes: [String]) -> String {
        notes.enumerated().map { "### \(prompts.label($0.offset + 1))\n\($0.element)" }.joined(separator: "\n\n")
    }
}
