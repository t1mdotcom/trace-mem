import CoreGraphics
import Testing
@testable import TraceMem

private let alt = CGEventFlags.maskAlternate.rawValue
private let cmd = CGEventFlags.maskCommand.rawValue

@Test func modifierOnlyHold() {
    var m = HotkeyMatcher(binding: .default) // right ⌥, hold
    #expect(m.handle(type: .flagsChanged, keyCode: 0x3D, flags: alt) == .init(action: .start, consume: false))
    #expect(m.handle(type: .flagsChanged, keyCode: 0x3D, flags: alt) == .init(action: .none, consume: false)) // dup
    #expect(m.handle(type: .flagsChanged, keyCode: 0x3D, flags: 0) == .init(action: .stop, consume: false))
    // left ⌥ (0x3A) must not match
    #expect(m.handle(type: .flagsChanged, keyCode: 0x3A, flags: alt) == .init(action: .none, consume: false))
}

@Test func keyWithModifiersHoldConsumesOnlyMatches() {
    // ⌥+Space hold
    let b = HotkeyBinding(keyCode: 49, modifiers: alt, isModifierKey: false, mode: .hold)
    var m = HotkeyMatcher(binding: b)
    // plain space passes through (V13)
    #expect(m.handle(type: .keyDown, keyCode: 49, flags: 0) == .init(action: .none, consume: false))
    #expect(m.handle(type: .keyUp, keyCode: 49, flags: 0) == .init(action: .none, consume: false))
    // ⌘+Space (Spotlight) passes through
    #expect(m.handle(type: .keyDown, keyCode: 49, flags: cmd) == .init(action: .none, consume: false))
    // ⌥+Space starts, autorepeat swallowed, release (⌥ already up) stops
    #expect(m.handle(type: .keyDown, keyCode: 49, flags: alt) == .init(action: .start, consume: true))
    #expect(m.handle(type: .keyDown, keyCode: 49, flags: alt, autorepeat: true) == .init(action: .none, consume: true))
    #expect(m.handle(type: .keyUp, keyCode: 49, flags: 0) == .init(action: .stop, consume: true))
    // other keys untouched
    #expect(m.handle(type: .keyDown, keyCode: 0, flags: alt) == .init(action: .none, consume: false))
}

/// B6 / V21: toggle decides from the app's recording state, so a rejected start (blocked, meeting)
/// does not leave the matcher believing it is recording.
@Test func toggleFollowsAppRecordingState() {
    let b = HotkeyBinding(keyCode: 0x60, modifiers: 0, isModifierKey: false, mode: .toggle) // F5
    var m = HotkeyMatcher(binding: b)
    #expect(m.handle(type: .keyDown, keyCode: 0x60, flags: 0, isRecording: false).action == .start)
    #expect(m.handle(type: .keyUp, keyCode: 0x60, flags: 0, isRecording: false).action == .none)
    // app ignored the start → still not recording → next press must start again, not stop
    #expect(m.handle(type: .keyDown, keyCode: 0x60, flags: 0, isRecording: false).action == .start)
    #expect(m.handle(type: .keyUp, keyCode: 0x60, flags: 0, isRecording: true).action == .none)
    #expect(m.handle(type: .keyDown, keyCode: 0x60, flags: 0, isRecording: true).action == .stop)
}

/// B5 / V20: ⌥ rechts held + L (= "@" on German layouts) is typing, not dictation.
@Test func modifierOnlyComboCancelsAndPassesThrough() {
    var m = HotkeyMatcher(binding: .default) // right ⌥, hold
    #expect(m.handle(type: .flagsChanged, keyCode: 0x3D, flags: alt).action == .start)
    #expect(m.handle(type: .keyDown, keyCode: 0x25, flags: alt) == .init(action: .cancel, consume: false))
    #expect(m.handle(type: .keyDown, keyCode: 0x25, flags: alt) == .init(action: .none, consume: false)) // once
    #expect(m.handle(type: .keyUp, keyCode: 0x25, flags: alt).action == .none)
    #expect(m.handle(type: .flagsChanged, keyCode: 0x3D, flags: 0).action == .none) // no stop → no inject
    // a clean press afterwards works as usual
    #expect(m.handle(type: .flagsChanged, keyCode: 0x3D, flags: alt).action == .start)
    #expect(m.handle(type: .flagsChanged, keyCode: 0x3D, flags: 0).action == .stop)
}

@Test func modifierOnlyToggleComboCancelsOnlyItsOwnStart() {
    var m = HotkeyMatcher(binding: HotkeyBinding(keyCode: 0x3D, modifiers: 0, isModifierKey: true, mode: .toggle))
    #expect(m.handle(type: .flagsChanged, keyCode: 0x3D, flags: alt, isRecording: false).action == .start)
    #expect(m.handle(type: .keyDown, keyCode: 0x25, flags: alt, isRecording: true).action == .cancel)
    _ = m.handle(type: .flagsChanged, keyCode: 0x3D, flags: 0)
    // stop press: a key typed while ⌥ is still down must not cancel anything
    #expect(m.handle(type: .flagsChanged, keyCode: 0x3D, flags: alt, isRecording: true).action == .stop)
    #expect(m.handle(type: .keyDown, keyCode: 0x25, flags: alt).action == .none)
}
