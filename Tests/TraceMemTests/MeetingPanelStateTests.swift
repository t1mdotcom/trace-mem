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
