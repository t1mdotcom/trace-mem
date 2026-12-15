/// Pipeline phase of the app.
enum AppState: String, Sendable {
    case idle = "Bereit"
    case recording = "Aufnahme…"
    case transcribing = "Transkribiere…"
    case cleanup = "Korrigiere…"
    case meeting = "Meeting läuft…"

    var symbol: String {
        switch self {
        case .idle: "waveform"
        case .recording: "waveform.circle.fill"
        case .transcribing, .cleanup: "ellipsis.circle"
        case .meeting: "record.circle.fill"
        }
    }
}

/// What the menu status line and the icon show, and whether a recording may start. Pure, tested.
/// V19: only blockers (missing permission V4, speech model V6) stop dictation. Errors are notices.
struct AppStatus: Equatable, Sendable {
    /// Declaration order = display priority.
    enum Blocker: CaseIterable, Sendable { case permission, model }

    var phase: AppState = .idle
    /// Last transient problem. Shown until the next start, never blocks.
    var notice: String?
    private(set) var blockers: [Blocker: String] = [:]

    /// V11 + V19: hotkey or meeting may start.
    var canStart: Bool { phase == .idle && blockers.isEmpty }

    /// nil clears the blocker.
    mutating func setBlocker(_ blocker: Blocker, _ reason: String?) { blockers[blocker] = reason }

    /// Highest-priority blocker reason, if any.
    var blockerReason: String? { Blocker.allCases.lazy.compactMap { blockers[$0] }.first }

    /// A started action failed: show why and return to idle, so the next press works again.
    mutating func fail(_ reason: String) {
        notice = reason
        phase = .idle
    }

    var title: String {
        if phase == .idle, let reason = blockerReason { return "Blockiert – \(reason)" }
        return notice.map { "\(phase.rawValue) – \($0)" } ?? phase.rawValue
    }

    var symbol: String {
        guard phase == .idle else { return phase.symbol }
        if !blockers.isEmpty { return "exclamationmark.triangle" }
        return notice == nil ? phase.symbol : "waveform.badge.exclamationmark"
    }
}
