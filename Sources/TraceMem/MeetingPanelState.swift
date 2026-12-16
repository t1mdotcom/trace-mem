import CoreGraphics
import Foundation

/// The finished meeting file and why the summary is missing, if it is.
struct MeetingResult: Equatable, Sendable {
    var file: URL
    var summaryNote: String?
    /// The summary failed but the transcript is kept in memory: the panel offers "Wiederholen" (F10).
    var canRetrySummary = false
}

/// What the meeting panel shows while recording: silent sources and lines written per source.
struct MeetingLive: Equatable, Sendable {
    /// Silent sources; value = nothing heard since the start.
    var silent: [MeetingSource: Bool] = [:]
    var lines: [MeetingSource: Int] = [:]

    /// Hint under the strips, e.g. "Andere: noch kein Ton – Systemaudio-Freigabe prüfen".
    var hint: String? {
        let parts = MeetingSource.allCases.compactMap { s -> String? in
            guard let never = silent[s] else { return nil }
            guard never else { return "\(s.rawValue): seit 30 s still" }
            return s == .others ? "Andere: noch kein Ton – Systemaudio-Freigabe prüfen" : "Ich: noch kein Ton – Mikrofon prüfen"
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Meeting panel (O11). The controller sets the sequence: starting → recording → (finishing → summarizing) → done.
enum MeetingPanelState: Equatable, Sendable {
    case starting
    case recording(MeetingLive)
    /// Stop pressed: the transcribers finish the last words.
    case finishing
    /// The summary provider runs (each request up to `Cleanup.summaryTimeout`); long meetings in parts (F10).
    case summarizing(SummaryProgress)
    case done(MeetingResult)

    /// Header label, German, uppercase like the HUD.
    var title: String {
        switch self {
        case .starting: "STARTE"
        case .recording: "MEETING"
        case .finishing: "SCHLIESSE AB"
        case .summarizing: "ZUSAMMENFASSUNG"
        case .done: "FERTIG"
        }
    }

    /// Line under the header (nil = none).
    var message: String? {
        switch self {
        case .starting: "Mikrofon und Systemaudio werden geöffnet…"
        case .recording(let live): live.hint
        case .finishing: "Transkript wird abgeschlossen…"
        case .summarizing(.whole): "Zusammenfassung läuft…"
        case .summarizing(.part(let i, let n)): "Zusammenfassung: Teil \(i) von \(n)…"
        case .summarizing(.merging): "Zusammenfassung: Teile werden zusammengeführt…"
        case .done(let r): r.summaryNote
        }
    }

    /// Same kind of state (recording updates keep the timecode and do not re-announce).
    func sameKind(as other: MeetingPanelState) -> Bool {
        switch (self, other) {
        case (.starting, .starting), (.recording, .recording), (.finishing, .finishing), (.summarizing, .summarizing),
             (.done, .done): true
        default: false
        }
    }

    /// Spoken by VoiceOver when the kind of state changes.
    var announcement: String {
        switch self {
        case .starting: "Meeting startet"
        case .recording: "Meeting-Aufnahme läuft"
        case .finishing: "Meeting beendet, Transkript wird abgeschlossen"
        case .summarizing: "Zusammenfassung läuft"
        case .done(let r): r.summaryNote.map { "Meeting gespeichert, \($0)" } ?? "Meeting gespeichert"
        }
    }
}

/// Where the movable meeting panel goes: the remembered top-left corner, kept fully on screen (display gone,
/// resolution changed), else the top-right corner of the visible area.
enum PanelPlacement {
    /// Visible frame of the display holding the remembered top-left corner (edges included); the main display when
    /// none does or nothing is remembered. After a restart the panel has no screen yet, so this picks it.
    static func screen(containing topLeft: CGPoint?, screens: [CGRect], main: CGRect) -> CGRect {
        guard let p = topLeft else { return main }
        return screens.first { p.x >= $0.minX && p.x <= $0.maxX && p.y >= $0.minY && p.y <= $0.maxY } ?? main
    }

    static func origin(savedTopLeft: CGPoint?, size: CGSize, visible: CGRect, inset: CGFloat = 12) -> CGPoint {
        let topLeft = savedTopLeft ?? CGPoint(x: visible.maxX - size.width - inset, y: visible.maxY - inset)
        let x = min(max(topLeft.x, visible.minX), visible.maxX - size.width)
        let y = min(max(topLeft.y - size.height, visible.minY), visible.maxY - size.height)
        return CGPoint(x: x.rounded(), y: y.rounded())
    }
}
