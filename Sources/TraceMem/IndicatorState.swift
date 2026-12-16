/// What the recording HUD shows (V28). The controller sets the sequence; the panel renders it.
/// Terminal states (`linger` ≠ nil) stay briefly, then the panel hides itself.
enum IndicatorState: Equatable, Sendable {
    case listening
    case transcribing
    case cleanup
    /// Text was pasted; `note` names a fallback (e.g. cleanup skipped → raw text).
    case pasted(note: String?)
    /// Nothing to paste into (no text field, app not answering): the text is on the clipboard and in the history.
    case notPasted(String)
    /// Recording ended without recognized text.
    case empty
    /// Hotkey pressed while a blocker (permission, speech model) prevents recording.
    case blocked(String)
    case failed(String)

    /// Header label, German, uppercase like a device display.
    var title: String {
        switch self {
        case .listening: "AUFNAHME"
        case .transcribing: "TRANSKRIBIERE"
        case .cleanup: "KORRIGIERE"
        case .pasted: "EINGEFÜGT"
        case .notPasted: "NICHT EINGEFÜGT"
        case .empty: "NICHTS ERKANNT"
        case .blocked: "GESPERRT"
        case .failed: "FEHLER"
        }
    }

    /// Seconds the panel stays before hiding itself; nil while the flow is still running.
    var linger: Double? {
        switch self {
        case .listening, .transcribing, .cleanup: nil
        case .pasted: 1.2
        case .empty: 1.6
        case .blocked, .failed, .notPasted: 3.5
        }
    }

    /// Reason shown in the text area instead of the transcript.
    var message: String? {
        switch self {
        case .blocked(let reason), .failed(let reason), .notPasted(let reason): reason
        default: nil
        }
    }

    /// Spoken by VoiceOver when the state changes (O10).
    var announcement: String {
        switch self {
        case .listening: "Aufnahme läuft, sprich jetzt"
        case .transcribing: "Transkribiere"
        case .cleanup: "Korrigiere"
        case .pasted(let note): note.map { "Eingefügt, \($0)" } ?? "Eingefügt"
        case .notPasted(let reason): "Nicht eingefügt: \(reason)"
        case .empty: "Nichts erkannt"
        case .blocked(let reason): "Gesperrt: \(reason)"
        case .failed(let reason): "Fehler: \(reason)"
        }
    }
}

enum TextTail {
    /// The longest end of `text` that `fits`, starting at a word and prefixed with "…", so the newest words
    /// of a growing transcript stay visible (O2). `fits` measures the candidate in the target area.
    static func fitting(_ text: String, fits: (String) -> Bool) -> String {
        if fits(text) { return text }
        // candidate starts: after each space
        var starts: [String.Index] = []
        var i = text.startIndex
        while let space = text[i...].firstIndex(of: " ") {
            i = text.index(after: space)
            if i < text.endIndex { starts.append(i) }
        }
        func candidate(_ k: Int) -> String { "…" + text[starts[k]...] }
        // later start = shorter tail; find the earliest start whose tail fits
        var lo = 0, hi = starts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if fits(candidate(mid)) { hi = mid } else { lo = mid + 1 }
        }
        if lo < starts.count { return candidate(lo) }
        // a single word longer than the area: cut by characters
        var tail = Substring(text)
        while !tail.isEmpty, !fits("…" + tail) { tail = tail.dropFirst(max(1, tail.count / 8)) }
        return "…" + tail
    }
}
