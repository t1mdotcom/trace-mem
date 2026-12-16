import Testing
@testable import TraceMem

// O2 / V28: the HUD shows the newest words of a long transcript in two lines.

@Test func shortTextIsUnchanged() {
    #expect(TextTail.fitting("Hallo Welt") { $0.count <= 20 } == "Hallo Welt")
}

@Test func longTextKeepsNewestWordsFromAWordStart() {
    let text = "eins zwei drei vier fünf sechs sieben"
    let fit = TextTail.fitting(text) { $0.count <= 20 }
    #expect(fit == "…fünf sechs sieben")
    #expect(fit.count <= 20)
}

@Test func overlongSingleWordIsCutByCharacters() {
    let fit = TextTail.fitting(String(repeating: "x", count: 100)) { $0.count <= 10 }
    #expect(fit.hasPrefix("…") && fit.count <= 10 && fit.count > 1)
}

@Test func onlyFinishedStatesHideThemselves() {
    let running: [IndicatorState] = [.listening, .transcribing, .cleanup]
    let finished: [IndicatorState] = [.pasted(note: nil), .empty, .blocked("x"), .failed("x"), .notPasted("x")]
    #expect(running.allSatisfy { $0.linger == nil })
    #expect(finished.allSatisfy { ($0.linger ?? 0) > 0 })
}
