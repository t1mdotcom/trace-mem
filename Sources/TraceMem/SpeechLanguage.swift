import Foundation

/// A region whose language differs from the system language (menu "Region Deutschland: Deutsch verwenden").
struct RegionSuggestion: Equatable, Sendable {
    var regionName: String
    var locale: Locale
}

/// What the language menu shows (F8): the language "System" resolves to, the region alternative, installed models.
struct SpeechLanguages: Equatable, Sendable {
    /// Locale "System" resolves to.
    var system: Locale
    /// Name of the first preferred language when none of them has speech recognition (`system` is the fallback).
    var unsupportedPreferred: String?
    var regionSuggestion: RegionSuggestion?
    /// BCP-47 identifiers of installed speech models.
    var installed: Set<String> = []

    func isInstalled(_ locale: Locale) -> Bool { installed.contains(SpeechLanguage.id(locale)) }
}

/// Picks the speech locale for "System" (I.locale). Pure, tested; Speech lookups happen in `Dictation`.
enum SpeechLanguage {
    /// Used when no preferred language has a speech model.
    static let fallback = Locale(identifier: "de-DE")

    /// The supported locale for `wanted`: same language and region, else the language's usual region
    /// (de → DE, en → US), else any region of that language.
    static func match(_ wanted: Locale, in supported: [Locale]) -> Locale? {
        guard let lang = wanted.language.languageCode?.identifier else { return nil }
        let same = supported.filter { $0.language.languageCode?.identifier == lang }
        if let region = wanted.region?.identifier, let exact = same.first(where: { $0.region?.identifier == region }) {
            return exact
        }
        let usual = Locale(identifier: Locale.Language(identifier: lang).maximalIdentifier).region?.identifier
        if let usual, let m = same.first(where: { $0.region?.identifier == usual }) { return m }
        return same.min { $0.identifier < $1.identifier }
    }

    /// First entry of the user's preferred languages (`Locale.preferredLanguages`) that has a model. The region
    /// alone never switches the language: English macOS stays English, the menu offers the region language.
    static func system(preferred: [String], supported: [Locale]) -> Locale? {
        preferred.lazy.compactMap { match(Locale(identifier: $0), in: supported) }.first
    }

    /// The region's main language (DE → de-DE) if it is supported and not the language of `system`.
    static func regionSuggestion(region: String?, system: Locale, supported: [Locale]) -> RegionSuggestion? {
        guard let region,
              let lang = Locale(identifier: Locale.Language(identifier: "und-\(region)").maximalIdentifier)
                  .language.languageCode?.identifier,
              lang != system.language.languageCode?.identifier,
              let locale = match(Locale(identifier: "\(lang)-\(region)"), in: supported) else { return nil }
        return RegionSuggestion(regionName: menuLocale.localizedString(forRegionCode: region) ?? region, locale: locale)
    }

    static func languages(preferred: [String], region: String?, supported: [Locale], installed: [Locale]) -> SpeechLanguages {
        let picked = system(preferred: preferred, supported: supported)
        let system = picked ?? fallback
        return SpeechLanguages(
            system: system,
            unsupportedPreferred: picked == nil ? preferred.first.map { name(Locale(identifier: $0)) } : nil,
            regionSuggestion: regionSuggestion(region: region, system: system, supported: supported),
            installed: Set(installed.map(id)))
    }

    /// German UI name of the locale's language ("Englisch").
    static func name(_ locale: Locale) -> String {
        let code = locale.language.languageCode?.identifier
        return code.flatMap { menuLocale.localizedString(forLanguageCode: $0) } ?? locale.identifier
    }

    /// BCP-47 form ("de-DE") as stored in `settings.locale`.
    static func id(_ locale: Locale) -> String { locale.identifier(.bcp47) }

    private static let menuLocale = Locale(identifier: "de_DE")
}

/// One entry of the language menu and the settings picker; `id` nil = "System".
struct LanguageChoice: Equatable, Sendable {
    var title: String
    var id: String?
}

extension SpeechLanguage {
    /// "System (Englisch)" names the language "System" resolves to (O6, F8), never a raw identifier, then Deutsch,
    /// English and a custom saved locale. Each entry says when its speech model is not installed yet.
    static func choices(languages: SpeechLanguages?, locale: String?) -> [LanguageChoice] {
        func suffix(_ id: String) -> String {
            guard let languages, !languages.isInstalled(Locale(identifier: id)) else { return "" }
            return " – Modell nicht installiert"
        }
        let system = languages.map { "System (\(name($0.system)))" + suffix(id($0.system)) } ?? "System"
        var entries = [LanguageChoice(title: system, id: nil),
                       LanguageChoice(title: "Deutsch" + suffix("de-DE"), id: "de-DE"),
                       LanguageChoice(title: "English" + suffix("en-US"), id: "en-US")]
        if let custom = locale, !["de-DE", "en-US"].contains(custom) { // e.g. set via the region entry
            entries.append(LanguageChoice(title: name(Locale(identifier: custom)) + suffix(custom), id: custom))
        }
        return entries
    }

    /// With "System" chosen and a region language that differs (English macOS in Germany): an explicit entry for
    /// that language. The region alone never switches it (V36).
    static func regionChoice(languages: SpeechLanguages?, locale: String?) -> LanguageChoice? {
        guard locale == nil, let region = languages?.regionSuggestion else { return nil }
        return LanguageChoice(title: "Region \(region.regionName): \(name(region.locale)) verwenden", id: id(region.locale))
    }
}
