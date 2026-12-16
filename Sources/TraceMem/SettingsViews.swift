import AppKit
import SwiftUI

/// One pane of the settings window. Grouped forms on system material; every control has a visible label, so
/// VoiceOver reads label + value without extra work.
struct SettingsPaneView: View {
    let pane: SettingsPane
    @Bindable var model: SettingsModel

    var body: some View {
        Group {
            switch pane {
            case .general: GeneralPane(model: model)
            case .language: LanguagePane(model: model)
            case .correction: CorrectionPane(model: model)
            case .vocabulary: VocabularyPane(model: model)
            case .history: HistoryPane(model: model)
            case .permissions: PermissionsPane(model: model)
            case .about: AboutPane(model: model)
            }
        }
        .frame(width: 620)
    }
}

/// Grouped form sized to its content, with the settings save error on top (V24).
private struct SettingsForm<Content: View>: View {
    let model: SettingsModel
    @ViewBuilder var content: Content

    var body: some View {
        Form {
            if let error = model.saveError {
                Section { Warning(text: error) }
            }
            content
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct Warning: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(.red)
            .symbolRenderingMode(.multicolor)
    }
}

private struct Footnote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: Allgemein

private struct GeneralPane: View {
    @Bindable var model: SettingsModel

    var body: some View {
        SettingsForm(model: model) {
            Section {
                LabeledContent("Tastenkürzel") {
                    HStack(spacing: 10) {
                        Keycaps(keys: model.keycaps)
                        Button("Ändern…") { model.changeHotkey() }
                    }
                }
                Picker("Modus", selection: $model.hotkeyMode) {
                    Text("Halten zum Sprechen").tag(HotkeyBinding.Mode.hold)
                    Text("Drücken für Start und Stopp").tag(HotkeyBinding.Mode.toggle)
                }
                .pickerStyle(.radioGroup)
            } header: {
                Text("Hotkey")
            } footer: {
                Footnote("Wird bei gehaltenem Modifier-Hotkey eine weitere Taste gedrückt (z. B. ⌥L für „@“), bricht die Aufnahme ohne Einfügen ab.")
            }
            Section {
                Toggle("Töne bei Start und Stopp", isOn: $model.feedbackSounds)
                Toggle("Mitteilung bei Fehlern", isOn: $model.errorNotifications)
            } header: {
                Text("Rückmeldung")
            } footer: {
                Footnote("Beim ersten Einschalten fragt macOS nach der Erlaubnis für Mitteilungen. Ohne Erlaubnis steht ein Fehler nur im Aufnahme-Panel.")
            }
        }
    }
}

/// The binding as rounded key caps, read by VoiceOver as one element.
private struct Keycaps: View {
    let keys: [String]
    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                Text(key)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 5).fill(.background))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.separator))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Hotkey: \(keys.joined(separator: " "))")
    }
}

// MARK: Sprache und Mikrofon

private struct LanguagePane: View {
    @Bindable var model: SettingsModel

    var body: some View {
        SettingsForm(model: model) {
            Section {
                Picker("Spracherkennung", selection: $model.locale) {
                    ForEach(model.languageChoices, id: \.id) { choice in
                        Text(choice.title).tag(choice.id)
                    }
                }
                if let region = model.regionChoice {
                    LabeledContent("Vorschlag") {
                        Button(region.title) { model.locale = region.id }
                    }
                }
                LabeledContent("Sprachmodell") { SpeechModelStatus(model: model) }
            } header: {
                Text("Sprache")
            } footer: {
                Footnote("„System“ nimmt die erste bevorzugte Sprache aus Systemeinstellungen → Allgemein → Sprache & Region, für die es ein Spracherkennungsmodell gibt. Die Region allein schaltet die Sprache nie um.")
            }
            Section {
                Picker("Eingang", selection: $model.microphoneUID) {
                    Text("Automatisch (eingebautes bevorzugt)").tag(String?.none)
                    let entries = model.microphoneEntries
                    let physical = entries.filter { !$0.isVirtual }
                    let virtual = entries.filter(\.isVirtual)
                    if !physical.isEmpty {
                        Divider()
                        ForEach(physical, id: \.uid) { Text($0.title).tag(Optional($0.uid)) }
                    }
                    if !virtual.isEmpty {
                        Section("Virtuelle Geräte") {
                            ForEach(virtual, id: \.uid) { Text($0.title).tag(Optional($0.uid)) }
                        }
                    }
                }
            } header: {
                Text("Mikrofon")
            } footer: {
                Footnote("Ist das gewählte Gerät abgesteckt, steht es als „(nicht verbunden)“ in der Liste und aufgenommen wird automatisch. Bluetooth-Mikrofone werden nie automatisch gewählt, weil die Wiedergabe sonst auf das schlechtere Headset-Profil umschaltet.")
            }
        }
    }
}

private struct SpeechModelStatus: View {
    let model: SettingsModel

    var body: some View {
        let language = model.activeLanguage ?? "Sprache"
        switch model.speechModel {
        case .unknown:
            Text("wird geprüft…").foregroundStyle(.secondary)
        case .installed:
            Label("\(language) installiert", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .installing(let progress):
            HStack(spacing: 6) {
                if let progress {
                    ProgressView(value: progress).frame(width: 80)
                    Text("\(language) lädt \(Int(progress * 100)) %")
                } else {
                    ProgressView().controlSize(.small)
                    Text("\(language) wird geprüft…")
                }
            }
        case .missing:
            HStack {
                Label("\(language) nicht installiert", systemImage: "arrow.down.circle").foregroundStyle(.secondary)
                Button("Laden") { model.installSpeechModel() }
            }
        case .failed(let reason):
            HStack {
                Label(reason, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Button("Erneut versuchen") { model.installSpeechModel() }
            }
        }
    }
}

// MARK: Korrektur und Zusammenfassung

private struct CorrectionPane: View {
    @Bindable var model: SettingsModel

    /// First CLI provider in use (cleanup, then summary); the model field applies to it.
    private var cliProvider: Settings.Provider? {
        [model.provider, model.summaryProvider ?? model.provider].first(where: \.usesCLI)
    }

    private var modelPrompt: String {
        switch cliProvider {
        case .claude: "Standard (haiku)"
        case .codex: "Standardmodell der Codex-CLI"
        default: "nur für Claude und Codex"
        }
    }

    var body: some View {
        SettingsForm(model: model) {
            Section {
                Picker("Textkorrektur", selection: $model.provider) {
                    ForEach(Settings.Provider.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Meeting-Zusammenfassung", selection: $model.summaryProvider) {
                    Text("Wie Textkorrektur").tag(Settings.Provider?.none)
                    Divider()
                    ForEach(Settings.Provider.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                }
                LabeledContent("Modell") {
                    CommitTextField(label: "Modell", value: model.model, prompt: modelPrompt) { model.model = $0 }
                        .frame(maxWidth: 240)
                        .disabled(cliProvider == nil)
                }
                LabeledContent("Zeitlimit") {
                    Stepper(value: $model.cleanupTimeoutSeconds, in: 1...60, step: 0.5) {
                        Text("\(model.cleanupTimeoutSeconds, format: .number.precision(.fractionLength(1))) s")
                    }
                    .accessibilityValue("\(model.cleanupTimeoutSeconds, format: .number.precision(.fractionLength(1))) Sekunden")
                }
            } header: {
                Text("Anbieter")
            } footer: {
                Footnote("Apple Intelligence läuft auf dem Mac. Claude und Codex nutzen den Login der jeweiligen CLI und bekommen nur Text, nie Audio. Dauert die Korrektur länger als das Zeitlimit, wird der Rohtext eingefügt; Claude und Codex bekommen mindestens 15 s.")
            }
            Section {
                TextField("Beispieltext", text: $model.cleanupSample, axis: .vertical)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
                HStack {
                    Button("Jetzt testen") { Task { await model.runCleanupTrial() } }
                        .disabled(model.cleanupTrial == .running)
                    if model.cleanupTrial == .running { ProgressView().controlSize(.small) }
                }
                if case .done(let trial) = model.cleanupTrial { TrialResult(trial: trial, provider: model.provider) }
            } header: {
                Text("Kurztest")
            } footer: {
                Footnote("Schickt den Beispieltext durch Wörterbuch und Textkorrektur, ohne etwas einzufügen. Bei Claude und Codex gehen wie beim Diktat der Beispieltext und die Wörterbuch-Begriffe an die CLI, nie Audio.")
            }
        }
    }
}

private struct TrialResult: View {
    let trial: CleanupTrial
    let provider: Settings.Provider

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(trial.output).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Group {
                if let failure = trial.failure {
                    Label("Rohtext, Korrektur übersprungen: \(failure.description)", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                } else if provider == .none {
                    Label("Textkorrektur ist aus, nur das Wörterbuch wurde angewendet", systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                } else {
                    Label("\(provider.title) · \(trial.seconds, format: .number.precision(.fractionLength(1))) s",
                          systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }
            .font(.callout)
        }
    }
}

/// Text field that writes on Return or when it loses focus, not per keystroke (one save per edit, V39).
private struct CommitTextField: View {
    let label: String
    let value: String
    let prompt: String
    let commit: (String) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(label, text: $draft, prompt: Text(prompt))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .focused($focused)
            .onSubmit { commit(draft) }
            .onChange(of: focused) { _, isFocused in if !isFocused { commit(draft) } }
            .onChange(of: value) { _, newValue in if !focused { draft = newValue } }
            .onAppear { draft = value }
    }
}

// MARK: Wörterbuch (V40)

private struct VocabularyPane: View {
    @Bindable var model: SettingsModel
    @State private var selection = Set<Int>()
    @State private var editing: EntryDraft?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error = model.saveError { Warning(text: error) }
            if let message = model.vocabularyMessage { Warning(text: message) }
            if let doc = model.vocabulary {
                list(doc)
                HStack(spacing: 8) {
                    ControlGroup {
                        Button { editing = EntryDraft(index: nil, term: "", variants: "") } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel("Begriff hinzufügen")
                        Button {
                            model.removeVocabularyEntries(at: IndexSet(selection))
                            selection = []
                        } label: {
                            Image(systemName: "minus")
                        }
                        .accessibilityLabel("Ausgewählte Begriffe entfernen")
                        .disabled(selection.isEmpty)
                    }
                    .fixedSize()
                    Button("Bearbeiten…") { edit(selection.first, in: doc) }
                        .disabled(selection.count != 1)
                    Button("A–Z sortieren") {
                        model.sortVocabulary()
                        selection = []
                    }
                    .disabled(doc.entries.count < 2)
                    Spacer()
                    Button("Im Editor öffnen") { model.openVocabularyInEditor() }
                }
            } else {
                Button("Im Editor öffnen") { model.openVocabularyInEditor() }
            }
            Footnote("Ein Begriff pro Zeile in vocabulary.txt, so geschrieben, wie er im Text stehen soll. Fehlerkennungen werden durch den Begriff ersetzt. Kommentare in der Datei bleiben erhalten; Änderungen im Texteditor gelten genauso.")
        }
        .padding(20)
        .sheet(item: $editing) { draft in
            EntryEditor(draft: draft) { term, variants in
                if let index = draft.index {
                    return model.updateVocabularyEntry(at: index, term: term, variants: variants)
                }
                return model.addVocabularyEntry(term: term, variants: variants)
            }
        }
    }

    private func list(_ doc: VocabularyDocument) -> some View {
        List(selection: $selection) {
            ForEach(Array(doc.entries.enumerated()), id: \.offset) { index, entry in
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.term).fontWeight(.medium)
                    if !entry.variants.isEmpty {
                        Text(entry.variants.joined(separator: ", ")).font(.callout).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
                .tag(index)
            }
            .onMove { source, destination in
                model.moveVocabularyEntries(from: source, to: destination)
                selection = []
            }
        }
        .listStyle(.bordered(alternatesRowBackgrounds: true))
        .frame(height: 280)
        .overlay {
            if doc.entries.isEmpty {
                Text("Noch keine Begriffe").foregroundStyle(.secondary)
            }
        }
        .contextMenu(forSelectionType: Int.self) { items in
            Button("Bearbeiten…") { edit(items.first, in: doc) }.disabled(items.count != 1)
            Button("Entfernen") {
                model.removeVocabularyEntries(at: IndexSet(items))
                selection = []
            }
        } primaryAction: { items in
            edit(items.first, in: doc)
        }
    }

    private func edit(_ index: Int?, in doc: VocabularyDocument) {
        guard let index, doc.entries.indices.contains(index) else { return }
        let entry = doc.entries[index]
        editing = EntryDraft(index: index, term: entry.term, variants: entry.variants.joined(separator: ", "))
    }
}

private struct EntryDraft: Identifiable {
    let id = UUID()
    var index: Int?
    var term: String
    var variants: String
}

private struct EntryEditor: View {
    @Environment(\.dismiss) private var dismiss
    let draft: EntryDraft
    /// Returns the reason the entry was refused, nil when saved.
    let save: (String, String) -> String?
    @State private var term = ""
    @State private var variants = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.index == nil ? "Begriff hinzufügen" : "Begriff bearbeiten").font(.headline)
            Form {
                TextField("Begriff", text: $term, prompt: Text("z. B. Kubernetes"))
                TextField("Fehlerkennungen", text: $variants, prompt: Text("optional, kommagetrennt"))
            }
            if let error { Warning(text: error) }
            HStack {
                Spacer()
                Button("Abbrechen", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Sichern") {
                    error = save(term, variants)
                    if error == nil { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(term.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear {
            term = draft.term
            variants = draft.variants
        }
    }
}

// MARK: Verlauf

private struct HistoryPane: View {
    @Bindable var model: SettingsModel
    @State private var confirmClear = false

    var body: some View {
        SettingsForm(model: model) {
            Section {
                Toggle("Verlauf speichern", isOn: $model.historyEnabled)
                Picker("Anzahl", selection: $model.historyLimit) {
                    ForEach(model.historyLimitChoices, id: \.self) { Text("letzte \($0)").tag($0) }
                }
                .disabled(!model.historyEnabled)
                LabeledContent("Gespeichert") {
                    Text(model.historyCount == 1 ? "1 Diktat" : "\(model.historyCount) Diktate")
                }
                LabeledContent("Verlauf löschen") {
                    Button("Löschen…", role: .destructive) { confirmClear = true }
                        .disabled(model.historyCount == 0)
                }
            } header: {
                Text("Letzte Diktate")
            } footer: {
                Footnote("Die letzten Diktate stehen im Menü unter „Letzte Diktate“ zum erneuten Einfügen oder Kopieren. Gespeichert nur lokal in history.json, nur für deinen Benutzer lesbar, nie im Log. Ausschalten löscht die Datei.")
            }
        }
        .confirmationDialog("Verlauf löschen?", isPresented: $confirmClear) {
            Button("Löschen", role: .destructive) { model.clearHistory() }
        } message: {
            Text(model.historyCount == 1 ? "Das gespeicherte Diktat wird entfernt." : "Alle \(model.historyCount) gespeicherten Diktate werden entfernt.")
        }
    }
}

// MARK: Berechtigungen (V4)

private struct PermissionsPane: View {
    let model: SettingsModel

    var body: some View {
        SettingsForm(model: model) {
            Section {
                ForEach(PermissionKind.allCases, id: \.self) { kind in
                    PermissionRow(kind: kind, state: model.permissions[kind]) { model.fixPermission(kind) }
                }
            } header: {
                Text("Berechtigungen")
            } footer: {
                Footnote("Systemaudio lässt sich nicht abfragen: Hört ein Meeting 30 Sekunden lang nichts von den anderen, warnt die App. Die Erlaubnis für Mitteilungen fragt macOS ab, wenn du „Mitteilung bei Fehlern“ einschaltest. Der Status aktualisiert sich, wenn du aus den Systemeinstellungen zurückkommst.")
            }
        }
    }
}

private struct PermissionRow: View {
    let kind: PermissionKind
    let state: PermissionState?
    let fix: () -> Void

    private var info: (title: String, purpose: String, symbol: String) {
        switch kind {
        case .microphone: ("Mikrofon", "Aufnahme für Diktat und Meeting", "mic")
        case .accessibility: ("Bedienungshilfen", "Globaler Hotkey und Einfügen per ⌘V", "accessibility")
        case .systemAudio: ("Systemaudio-Aufnahme", "„Andere“ im Meeting (Teams, Zoom, Browser)", "speaker.wave.2")
        case .notifications: ("Mitteilungen", "Fehler als Mitteilung, wenn eingeschaltet", "bell")
        }
    }

    private var status: (text: String, symbol: String, color: Color) {
        switch state {
        case .granted: ("Erteilt", "checkmark.circle.fill", .green)
        case .denied: ("Fehlt", "xmark.circle.fill", .red)
        case .notAsked: ("Noch nicht gefragt", "questionmark.circle", .orange)
        case .notQueryable: ("Nicht abfragbar", "minus.circle", .secondary)
        case nil: ("wird geprüft…", "ellipsis.circle", .secondary)
        }
    }

    private var buttonTitle: String {
        switch (kind, state) {
        case (.microphone, .notAsked), (.accessibility, .denied), (.microphone, .denied): "Erteilen…"
        default: "Systemeinstellungen…"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: info.symbol)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(info.title)
                Text(info.purpose).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Label(status.text, systemImage: status.symbol)
                .foregroundStyle(status.color)
                .font(.callout)
            Button(buttonTitle, action: fix)
                .accessibilityLabel("\(info.title): \(buttonTitle)")
        }
        .accessibilityElement(children: .contain)
    }
}

// MARK: Über

private struct AboutPane: View {
    let model: SettingsModel

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)
            VStack(spacing: 4) {
                Text("trace-mem").font(.title).fontWeight(.semibold)
                Text("Version \(model.appVersion)").foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text("Push-to-talk-Diktat und Meeting-Transkription, vollständig auf dem Mac. Audio verlässt das Gerät nie.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Meetings-Ordner öffnen") { model.openMeetingsFolder() }
                Button("Log öffnen") { model.openLog() }
                Button("Projekt auf GitHub") { model.openProjectPage() }
            }
            if let error = model.openError { Warning(text: error) }
        }
        .padding(30)
        .frame(maxWidth: .infinity)
    }
}
