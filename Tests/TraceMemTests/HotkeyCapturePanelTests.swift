import AppKit
import Testing
@testable import TraceMem

/// B7 / V22: the red close button must end the capture like Esc. Before, the key monitor stayed
/// installed (next modifier press became the hotkey) and the global hotkey stayed off.
@MainActor @Test func closeButtonEndsCapture() {
    _ = NSApplication.shared
    let panel = HotkeyCapturePanel()
    var results: [HotkeyBinding?] = []
    panel.begin(current: .default) { results.append($0) }
    #expect(panel.isCapturing)

    panel.window?.performClose(nil)

    #expect(!panel.isCapturing)
    #expect(panel.window == nil)
    #expect(results == [nil])
}

@MainActor @Test func reopeningReportsThePreviousCaptureOnce() {
    _ = NSApplication.shared
    let panel = HotkeyCapturePanel()
    var first: [HotkeyBinding?] = [], second: [HotkeyBinding?] = []
    panel.begin(current: .default) { first.append($0) }
    panel.begin(current: .default) { second.append($0) }
    #expect(first == [nil])
    panel.window?.performClose(nil)
    #expect(first == [nil])
    #expect(second == [nil])
}
