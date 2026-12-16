/// Result of pasting a dictation (I.inject). `notPasted`: no ⌘V was sent, the text was left on the clipboard.
enum PasteOutcome: Equatable, Sendable {
    case pasted
    case notPasted(String)
}

/// Whether the focused app can take a paste, from Accessibility lookups (F6). Pure, tested.
/// Only clear failures skip the paste: apps that expose little Accessibility (Electron, games) still get ⌘V.
enum PasteTarget {
    /// Outcome of one Accessibility attribute lookup.
    enum Lookup: Sendable { case value, noValue, timeout, failed }

    /// nil = paste; otherwise the reason it would go nowhere.
    /// - focusedElement: system-wide focused UI element.
    /// - focusedWindow: focused window of the frontmost app (only asked when there is no focused element).
    static func blocker(focusedElement: Lookup, focusedWindow: Lookup?) -> String? {
        switch focusedElement {
        case .value, .failed: return nil // text field or something unknown: try it
        case .timeout: return "App reagiert nicht"
        case .noValue:
            switch focusedWindow {
            case .noValue: return "Kein Textfeld aktiv"
            case .timeout: return "App reagiert nicht"
            case .value, .failed, nil: return nil
            }
        }
    }
}
