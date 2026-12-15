import CoreGraphics
import Testing
@testable import TraceMem

@Test func silenceHintNamesTheSourceAndTheLikelyCause() {
    #expect(MeetingLive().hint == nil)
    #expect(MeetingLive(silent: [.others: true]).hint == "Andere: noch kein Ton – Systemaudio-Freigabe prüfen")
    #expect(MeetingLive(silent: [.me: true, .others: false]).hint == "Ich: noch kein Ton – Mikrofon prüfen · Andere: seit 30 s still")
    #expect(MeetingPanelState.recording(MeetingLive()).message == nil)
}

/// The remembered position must never put the panel off screen (display unplugged, resolution changed).
@Test func panelPlacementKeepsThePanelOnScreen() {
    let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
    let size = CGSize(width: 460, height: 200)
    // default: top-right corner
    #expect(PanelPlacement.origin(savedTopLeft: nil, size: size, visible: visible) == CGPoint(x: 968, y: 663))
    // remembered top-left corner is kept
    #expect(PanelPlacement.origin(savedTopLeft: CGPoint(x: 100, y: 500), size: size, visible: visible) == CGPoint(x: 100, y: 300))
    // saved on a second display that is gone → pulled back inside
    #expect(PanelPlacement.origin(savedTopLeft: CGPoint(x: 2600, y: 1400), size: size, visible: visible) == CGPoint(x: 980, y: 675))
    #expect(PanelPlacement.origin(savedTopLeft: CGPoint(x: -300, y: 50), size: size, visible: visible) == CGPoint(x: 0, y: 0))
}

/// Review #6: after a restart the panel has no screen yet; the remembered corner picks its display, the main one only
/// when no display contains it.
@Test func panelRestoresOnTheDisplayHoldingTheSavedCorner() {
    let main = CGRect(x: 0, y: 0, width: 1440, height: 875)
    let right = CGRect(x: 1440, y: -200, width: 2560, height: 1415)
    #expect(PanelPlacement.screen(containing: CGPoint(x: 3000, y: 1215), screens: [main, right], main: main) == right)
    #expect(PanelPlacement.screen(containing: CGPoint(x: 1000, y: 875), screens: [main, right], main: main) == main) // top edge
    #expect(PanelPlacement.screen(containing: CGPoint(x: 5000, y: 300), screens: [main, right], main: main) == main)
    #expect(PanelPlacement.screen(containing: nil, screens: [main, right], main: main) == main)
}
