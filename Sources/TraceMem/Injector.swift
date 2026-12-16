import AppKit
import CoreGraphics

/// V3: full copy of the pasteboard contents so restore() brings back every type, not only strings.
struct PasteboardSnapshot {
    private let items: [NSPasteboardItem]

    init(_ pb: NSPasteboard) {
        items = (pb.pasteboardItems ?? []).map { src in
            let copy = NSPasteboardItem()
            for type in src.types {
                if let data = src.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
    }

    func restore(to pb: NSPasteboard) {
        pb.clearContents()
        if !items.isEmpty { pb.writeObjects(items) }
    }
}

enum Injector {
    /// Puts `text` into the focused app via pasteboard + synthetic ⌘V, then restores the pasteboard (V3).
    /// Clearly nowhere to paste (no focused field and window, app not answering) → no ⌘V, the text stays on the
    /// clipboard for a manual ⌘V instead (V35).
    @MainActor
    static func paste(_ text: String, pasteboard pb: NSPasteboard = .general) async -> PasteOutcome {
        if let reason = blocker() {
            copy(text, pasteboard: pb)
            return .notPasted(reason)
        }
        let snapshot = PasteboardSnapshot(pb)
        pb.clearContents()
        pb.setString(text, forType: .string)

        let src = CGEventSource(stateID: .combinedSessionState)
        let vKey: CGKeyCode = 9 // kVK_ANSI_V
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: false) else {
            return .notPasted("Tastendruck nicht möglich") // text stays on the clipboard
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)

        // Give the target app time to read the pasteboard before restoring (I.inject: 200ms).
        try? await Task.sleep(for: .milliseconds(200))
        snapshot.restore(to: pb)
        return .pasted
    }

    /// Copies `text` to the clipboard (menu "Letzte Diktate → Kopieren", paste fallback).
    @MainActor
    static func copy(_ text: String, pasteboard pb: NSPasteboard = .general) {
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    /// Name of the app that will receive the paste.
    @MainActor
    static var frontmostAppName: String? { NSWorkspace.shared.frontmostApplication?.localizedName }

    /// Asks Accessibility where the keyboard focus is; each lookup waits at most 0.3 s (hung app = timeout).
    @MainActor
    private static func blocker() -> String? {
        let system = AXUIElementCreateSystemWide()
        // on the system-wide element this is the process-wide default: back to the system default (0) afterwards
        AXUIElementSetMessagingTimeout(system, 0.3)
        defer { AXUIElementSetMessagingTimeout(system, 0) }
        let front = NSWorkspace.shared.frontmostApplication
        let element = lookup(system, "AXFocusedUIElement")
        var window: PasteTarget.Lookup?
        if element == .noValue, let pid = front?.processIdentifier {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.3)
            window = lookup(app, "AXFocusedWindow")
        }
        if element == .timeout || window == .timeout { // also apps with weak AX support: keep false positives visible
            Diag.log("paste: AX timeout at \(front?.bundleIdentifier ?? "unknown app")") // V25: app id only
        }
        return PasteTarget.blocker(focusedElement: element, focusedWindow: window)
    }

    private static func lookup(_ element: AXUIElement, _ attribute: String) -> PasteTarget.Lookup {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, attribute as CFString, &value) {
        case .success: return value == nil ? .noValue : .value
        case .noValue: return .noValue
        case .cannotComplete: return .timeout
        default: return .failed
        }
    }
}
