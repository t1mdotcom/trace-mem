import Testing
@testable import TraceMem

/// B4 / V19: a single failure must not lock the hotkey until restart.
@Test func failureLeavesDictationStartable() {
    var s = AppStatus()
    s.phase = .recording
    s.fail("Aufnahme: Mikrofon antwortet nicht")
    #expect(s.canStart)
    #expect(s.title == "Bereit – Aufnahme: Mikrofon antwortet nicht")
    #expect(s.symbol != AppState.idle.symbol) // problem stays visible in the icon
}

@Test func blockersGateStartUntilCleared() {
    var s = AppStatus()
    s.setBlocker(.model, "Sprachmodell lädt 40%")
    s.setBlocker(.permission, "Berechtigung fehlt")
    #expect(!s.canStart)
    #expect(s.title == "Blockiert – Berechtigung fehlt")
    s.setBlocker(.permission, nil)
    #expect(s.title == "Blockiert – Sprachmodell lädt 40%")
    s.setBlocker(.model, nil)
    #expect(s.canStart)
    #expect(s.title == "Bereit")
}

@Test func busyPhaseRejectsStart() { // V11
    var s = AppStatus()
    s.phase = .meeting
    #expect(!s.canStart)
}
