import Foundation
import Testing
@testable import TraceMem

private let supported = ["de_DE", "de_AT", "de_CH", "en_US", "en_GB", "en_AU", "fr_FR"].map(Locale.init(identifier:))

private func ids(_ l: Locale?) -> String? { l.map(SpeechLanguage.id) }

@Test func matchPrefersExactRegionThenTheUsualOne() {
    #expect(ids(SpeechLanguage.match(Locale(identifier: "de-AT"), in: supported)) == "de-AT")
    #expect(ids(SpeechLanguage.match(Locale(identifier: "en-DE"), in: supported)) == "en-US") // English, region DE
    #expect(ids(SpeechLanguage.match(Locale(identifier: "de"), in: supported)) == "de-DE")
    #expect(ids(SpeechLanguage.match(Locale(identifier: "en"), in: supported)) == "en-US")
    #expect(SpeechLanguage.match(Locale(identifier: "ja-JP"), in: supported) == nil)
}

/// Tim's Mac: English macOS, preferred [en-US, en-DE], region DE. "System" stays English (the user chose English
/// as system language); the menu offers German for the region instead of switching silently.
@Test func englishSystemWithGermanRegionStaysEnglishAndOffersGerman() {
    let l = SpeechLanguage.languages(preferred: ["en-US", "en-DE"], region: "DE", supported: supported,
                                     installed: [Locale(identifier: "en_US")])
    #expect(ids(l.system) == "en-US")
    #expect(l.unsupportedPreferred == nil)
    #expect(l.regionSuggestion?.regionName == "Deutschland")
    #expect(ids(l.regionSuggestion?.locale) == "de-DE")
    #expect(SpeechLanguage.name(l.regionSuggestion!.locale) == "Deutsch")
    #expect(l.isInstalled(Locale(identifier: "en-US")))
    #expect(!l.isInstalled(Locale(identifier: "de-DE")))
}

/// F8: German further down the preferred list wins over `Locale.current` when the first entry has no model.
@Test func firstPreferredLanguageWithAModelWins() {
    #expect(ids(SpeechLanguage.system(preferred: ["ja-JP", "de-DE", "en-US"], supported: supported)) == "de-DE")
    #expect(ids(SpeechLanguage.system(preferred: ["de-CH", "en-US"], supported: supported)) == "de-CH")
    #expect(SpeechLanguage.system(preferred: ["ja-JP"], supported: supported) == nil)
    #expect(SpeechLanguage.system(preferred: [], supported: supported) == nil)
}

@Test func noRegionHintWhenRegionMatchesOrIsUnsupported() {
    let german = SpeechLanguage.languages(preferred: ["de-DE"], region: "DE", supported: supported, installed: [])
    #expect(german.regionSuggestion == nil)
    let swissGermanRegion = SpeechLanguage.languages(preferred: ["de-CH"], region: "CH", supported: supported, installed: [])
    #expect(swissGermanRegion.regionSuggestion == nil) // CH → de, same language
    let japan = SpeechLanguage.languages(preferred: ["en-US"], region: "JP", supported: supported, installed: [])
    #expect(japan.regionSuggestion == nil) // Japanese has no model here
    #expect(SpeechLanguage.languages(preferred: ["en-US"], region: nil, supported: supported, installed: []).regionSuggestion == nil)
}

@Test func noPreferredLanguageSupportedFallsBackToGermanAndNamesTheWish() {
    let l = SpeechLanguage.languages(preferred: ["ja-JP"], region: "JP", supported: supported, installed: [])
    #expect(ids(l.system) == "de-DE")
    #expect(l.unsupportedPreferred == "Japanisch")
}

/// Menu and settings window share the entries: "System (<Sprache>)", missing models, custom locale, region entry.
@Test func languageChoicesNameSystemMissingModelsAndRegion() {
    let l = SpeechLanguage.languages(preferred: ["en-US"], region: "DE", supported: supported,
                                     installed: [Locale(identifier: "en_US")])
    #expect(SpeechLanguage.choices(languages: l, locale: nil).map(\.title)
            == ["System (Englisch)", "Deutsch – Modell nicht installiert", "English"])
    #expect(SpeechLanguage.choices(languages: nil, locale: nil).first == LanguageChoice(title: "System", id: nil))
    #expect(SpeechLanguage.choices(languages: l, locale: "de-AT").last == LanguageChoice(title: "Deutsch – Modell nicht installiert", id: "de-AT"))
    #expect(SpeechLanguage.regionChoice(languages: l, locale: nil) == LanguageChoice(title: "Region Deutschland: Deutsch verwenden", id: "de-DE"))
    #expect(SpeechLanguage.regionChoice(languages: l, locale: "en-US") == nil) // only offered while "System" is chosen
}
