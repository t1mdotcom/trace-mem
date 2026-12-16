# trace-mem

Push-to-talk-Diktat für macOS, vollständig on-device. Taste halten, sprechen, loslassen: der Text landet in der gerade fokussierten App. Vorbild ist Wispr Flow, nur ohne Cloud.

Zweiter Modus: Meeting-Transkription. Mikrofon und System-Audio werden parallel transkribiert und als Markdown-Datei gespeichert.

## Was es tut

1. Globaler Hotkey (frei wählbar, Modifier oder Tastenkombination, Halten- oder Umschalt-Modus) startet die Aufnahme.
2. Das Mikrofon geht direkt in Apples `SpeechAnalyzer` / `SpeechTranscriber`. Das Modell läuft lokal, Audio verlässt den Rechner nicht.
3. Ein kleines Panel unten in der Bildschirmmitte zeigt einen LED-Equalizer (Frequenzbalken aus dem Mikrofonsignal), die Laufzeit und den Zwischentext in zwei Zeilen. Danach zeigt es kurz „Transkribiere“, „Korrigiere“ und „Eingefügt“ oder den Fehlergrund, damit man ohne Menü sieht, was passiert. Bei „Bewegung reduzieren“ entfallen Animationen.
4. Nach dem Loslassen wird der erkannte Text über die Zwischenablage und ein synthetisches ⌘V eingefügt. Der vorherige Inhalt der Zwischenablage wird danach wiederhergestellt. Ist erkennbar kein Ziel da (kein Fenster mit Fokus, App reagiert nicht), sendet die App kein ⌘V, lässt den Text in der Zwischenablage und meldet „Nicht eingefügt“.
5. Optionale Textkorrektur (Füllwörter, Interpunktion, gesprochene Befehle wie "neuer Absatz"). Standard ist Apples on-device Modell über das `FoundationModels`-Framework, alternativ `claude -p` oder `codex exec` als Subprozess mit dem bestehenden Abo-Login der CLI. Schlägt der Schritt fehl oder dauert er länger als das Timeout, wird der Rohtext eingefügt und der Grund steht in der Statuszeile.
6. Eigenes Wörterbuch für Projektbegriffe (z. B. "Clintview"), siehe [Wörterbuch](#wörterbuch).
7. Verlauf **Letzte Diktate** im Menü: die letzten Diktate (Standard 20, einstellbar 5 bis 50; korrigierter Text und Rohtext, Uhrzeit, Ziel-App) mit **Erneut einfügen**, **Kopieren** und **Rohtext kopieren**. Gespeichert nur lokal in `~/Library/Application Support/trace-mem/history.json` (nur für den eigenen Benutzer lesbar, Rechte 0600), nie im Log und nicht im Time-Machine-Backup (die Datei ist vom Backup ausgenommen). **Verlauf löschen** leert ihn; in den Einstellungen lässt er sich ganz abschalten, dann wird die Datei gelöscht.
8. Einstellungsfenster (**Einstellungen…** im Menü oder ⌘,) für alles, was nicht ständig gebraucht wird, siehe [Einstellungen](#einstellungen).

## Meetings transkribieren

Menubar → **Meeting aufnehmen**. Zwei Quellen laufen parallel durch je einen eigenen on-device Transcriber:

| Quelle | Label | Technik |
|---|---|---|
| Mikrofon | `Ich` | eigene `AVCaptureSession` (wie beim Diktat) |
| System-Audio (Teams, Zoom, Browser…) | `Andere` | Core Audio Process Tap auf den gesamten Ausgabemix |

**Meeting beenden** (Menü oder Stopp im Meeting-Panel) schreibt `~/Documents/trace-mem/<YYYY-MM-DD_HH-mm>.md` fertig; das Panel bietet die Datei danach mit **Datei öffnen** an. Gibt es den Namen schon (zweites Meeting in derselben Minute), heißt die Datei `<…>_2.md`; bestehende Dateien werden nie überschrieben. Während der Aufnahme wird jedes fertige Segment sofort angehängt, ein Absturz verliert höchstens die letzten Sekunden. Die Zeitstempel kommen aus der Systemuhr (Host-Zeit) seit Meeting-Start, auch wenn das System-Audio zwischendurch nichts liefert. Ich- und Andere-Zeilen stehen in der gesprochenen Reihenfolge; eine noch laufende Äußerung hält spätere Zeilen kurz zurück. Ist ein Provider für die Zusammenfassung gewählt, kommt am Ende ein Abschnitt "Zusammenfassung" dazu, geschrieben in der Sprache des Meetings. Lange Meetings werden dafür in Teilen zusammengefasst und danach zusammengeführt, weil Apples on-device Modell nur etwa 4000 Token auf einmal verarbeitet; Claude und Codex bekommen den Text in einem Stück, solange er unter 300 000 Zeichen bleibt.

```
---
start: 2026-09-04T11:38:42+02:00
end: 2026-09-04T11:39:12+02:00
duration: 00:00:30
---

[00:00:00] Ich: Kurze Frage zum Release.
[00:00:03] Ich: Steht der Termin noch?

[00:00:06] Andere: Wir verschieben es auf nächste Woche.
```

Start und Ende stehen in Ortszeit mit Zeitzonen-Offset, passend zum Dateinamen. Jeder Sprecherwechsel beginnt einen neuen Absatz. Ältere Dateien (Zeit in UTC mit `Z`, ohne Leerzeilen) bleiben unverändert und haben dasselbe Zeilenformat.

Während des Meetings schwebt oben rechts ein kleines Panel im Stil des Aufnahme-HUD:

- Laufzeit, je ein LED-Equalizer für **Ich** (Mikrofon) und **Andere** (System-Audio) mit der Zahl der bisher geschriebenen Zeilen, Knopf **Stopp**.
- Hört eine Quelle 30 Sekunden lang nichts, wird ihr Streifen gedimmt und darunter steht ein Hinweis, z. B. „Andere: noch kein Ton – Systemaudio-Freigabe prüfen“.
- Nach dem Stopp: „Transkript wird abgeschlossen…“, dann bei gewähltem Provider „Zusammenfassung läuft…“ mit Fortschritt gegen das Zeitlimit (90 s je Anfrage; insgesamt mindestens 10 min, bei langen Meetings 2 min je Teil, höchstens 1 h), bei langen Meetings „Zusammenfassung: Teil 3 von 12…“ und „Teile werden zusammengeführt…“. Reißt Apple Intelligence das Gesamtlimit, rät der Hinweis, unter Einstellungen → Korrektur Claude oder Codex für die Zusammenfassung zu wählen. Die Datei mit dem Transkript ist da schon fertig: Während die Zusammenfassung läuft, gehen Diktat und das nächste Meeting sofort. **Abbrechen** im Panel oder ein neues Meeting bricht die Zusammenfassung ab. Am Ende „Fertig“ mit Dateiname, ggf. Grund für eine übersprungene Zusammenfassung (z. B. „Apple-Intelligence-Modell lädt noch“ oder „abgebrochen“) und dann **Wiederholen**, **Datei öffnen** und Schließen. Wiederholen schreibt die Zusammenfassung nachträglich in die Datei, solange sie seitdem niemand geändert hat.
- Das Panel lässt sich mit der Maus verschieben (die Position bleibt gespeichert) und mit **−** auf die Kopfzeile minimieren. Bei „Bewegung reduzieren“ gibt es keine Überblendungen und nur einfache Pegel.

Hinweise:

- Beim ersten Meeting fragt macOS nach **Systemaudio aufnehmen**. Die Freigabe steht unter Datenschutz & Sicherheit → Bildschirm- und Systemaudioaufnahme. Ohne Freigabe liefert macOS stumme Nullen statt eines Fehlers. Kommt 30 Sekunden lang kein Ton (auch wenn gar keine Puffer ankommen), warnt die App in der Statuszeile, bis wieder etwas zu hören ist; dasselbe gilt für ein stummes Mikrofon.
- Über Lautsprecher hört das Mikrofon auch die anderen Teilnehmer, dann tauchen Sätze doppelt auf. Mit Kopfhörern ist die Trennung sauber.
- Keine Sprecher-Erkennung innerhalb einer Quelle. Alle Gegenstellen heißen `Andere`.
- Sprache im Menü unter **Sprache** oder im Einstellungsfenster wählen. Standard ist „System“, siehe [Einstellungsfenster](#einstellungsfenster).
- Zum Skripten: `notifyutil -p dev.theinemann.trace-mem.meeting` schaltet den Meeting-Modus um.

## Voraussetzungen

- macOS 27 oder neuer, Apple Silicon. Grund: `AnalyzerInputConverter` aus dem Speech-Framework gibt es erst ab 27.
- Xcode 27 (Beta reicht). `xcode-select -p` muss auf Xcode zeigen, sonst nutzt `scripts/bundle.sh` automatisch `/Applications/Xcode-beta.app`.
- Für den Cleanup-Schritt: Apple Intelligence aktiviert (Standard) oder `claude` bzw. `codex` CLI eingeloggt.

## Installation

```bash
brew install --cask t1mdotcom/tap/trace-mem
```

Die App ist selbstsigniert und nicht notarisiert, Gatekeeper blockt den ersten Start. Freigeben über Systemeinstellungen → Datenschutz & Sicherheit → „Trotzdem öffnen“, oder:

```bash
xattr -dr com.apple.quarantine /Applications/trace-mem.app
```

Danach Mikrofon und Bedienungshilfen erlauben: Das Menü zeigt fehlende Berechtigungen an, Einstellungen → Berechtigungen zeigt alle.

## Bauen und starten

```bash
scripts/run.sh            # Debug-Build → build/trace-mem.app → open
scripts/bundle.sh release # nur bauen und signieren
swift test                # Unit-Tests
TRACE_MEM_AUDIO_TESTS=1 swift test --filter MicCaptureTests # echtes Mikrofon + Sprachmodell de-DE, nur lokal
```

GitHub Actions baut und testet jeden Pull Request und jeden Push auf `main` auf dem Runner `xcode-27` (`.github/workflows/ci.yml`). Bundle, Signatur und Release bleiben lokal, ebenso die Tests mit echtem Mikrofon. Veraltete APIs brechen den Build ab (`Package.swift`).

Das Projekt ist ein reines SwiftPM-Paket. `Package.swift` lässt sich direkt in Xcode öffnen, ein `.xcodeproj` gibt es absichtlich nicht.

### Code-Signatur und Berechtigungen

Die App braucht diese Berechtigungen. Fehlen Mikrofon oder Bedienungshilfen, steht ein Eintrag zum Erteilen im Menü; Einstellungen → Berechtigungen zeigt alle mit Status:

| Berechtigung | Wofür |
|---|---|
| Mikrofon | Aufnahme |
| Bedienungshilfen | Globaler Hotkey (CGEvent-Tap) und Einfügen per ⌘V |
| Systemaudio aufnehmen | Meeting-Modus, wird beim ersten Meeting abgefragt |
| Mitteilungen | optional: Fehler als Mitteilung, abgefragt beim Einschalten von „Mitteilung bei Fehlern“ |

macOS bindet die Freigabe für Bedienungshilfen an die Code-Signatur. Eine Ad-hoc-Signatur ändert sich bei jedem Build, die Freigabe wird dann still ungültig. `scripts/bundle.sh` signiert deshalb mit einem selbstsignierten Zertifikat namens `trace-mem dev`, wenn es im Login-Keychain liegt, sonst ad-hoc. Einmalig anlegen:

```bash
openssl req -x509 -newkey rsa:2048 -keyout key.pem -out cert.pem -days 3650 -nodes \
  -subj "/CN=trace-mem dev" -addext "keyUsage=digitalSignature" -addext "extendedKeyUsage=codeSigning"
openssl pkcs12 -export -out dev.p12 -inkey key.pem -in cert.pem -passout pass:x
security import dev.p12 -k ~/Library/Keychains/login.keychain-db -P x -T /usr/bin/codesign
rm key.pem dev.p12
```

Falls die Freigabe trotzdem hängt: `tccutil reset Accessibility dev.theinemann.trace-mem`, App neu starten, erneut erteilen.

Beim ersten Start lädt macOS das Sprachmodell für die eingestellte Sprache. Der Fortschritt steht mit dem Namen der Sprache in der Statuszeile des Menüs (z. B. „Sprachmodell Deutsch lädt 40 %“) und unter Einstellungen → Sprache, bis dahin ist die Aufnahme blockiert.

## Bedienung

Alles läuft über das Menubar-Icon (Wellenform):

- **Statuszeile**: Bereit, Aufnahme, Transkribiere, Korrigiere, Meeting läuft. Ist etwas schiefgegangen, steht der Grund dahinter und das Icon zeigt ein Warnzeichen; der nächste Hotkey-Druck funktioniert trotzdem. „Blockiert“ erscheint nur, solange eine Berechtigung oder das Sprachmodell fehlt.
- **Meeting aufnehmen / beenden**: siehe oben.
- **Letzte Diktate**: siehe oben.
- **Sprache** und **Mikrofon**: schnelles Umschalten, dieselben Einträge wie im Einstellungsfenster (siehe dort).
- Fehlt die Berechtigung für Mikrofon oder Bedienungshilfen, steht ein Eintrag „… fehlt – klicken zum Erteilen“ im Menü. Die Übersicht aller Berechtigungen ist im Einstellungsfenster.
- **Log öffnen** direkt unter der Statuszeile, solange sie einen Fehlergrund nennt.
- **Meetings-Ordner öffnen**, **Einstellungen…** (⌘,), **Beenden**.

Standard-Hotkey bis zur ersten Änderung: rechte ⌥ halten. Wird bei gehaltenem Modifier-Hotkey eine weitere Taste gedrückt (z. B. ⌥L für „@“), bricht die Aufnahme ohne Einfügen ab und die Taste kommt normal an.

### Einstellungsfenster

Ein normales macOS-Einstellungsfenster mit Symbolleiste. Es kommt nach vorn, ohne dass die App ein Dock-Icon bekommt, folgt hell/dunkel und der Akzentfarbe und ist mit VoiceOver bedienbar. Jede Änderung wird sofort gespeichert. Beim Schließen bekommt die App, die vorher vorne war, den Fokus zurück, damit das nächste Diktat dort landet.

| Bereich | Inhalt |
|---|---|
| Allgemein | Hotkey als Tastenkappen, **Ändern…** öffnet das Fenster zum Aufnehmen einer neuen Taste (einzelner Modifier wie rechte ⌥, Kombination wie ⌥ Leertaste oder eine Taste wie F5; Esc, „Abbrechen“ oder Schließen lassen die Belegung, ⌘Q und ⌘W sind gesperrt). Modus Halten oder Drücken für Start und Stopp. **Töne bei Start und Stopp** und **Mitteilung bei Fehlern**, beide anfangs aus. Die Erlaubnis für Mitteilungen fragt macOS nur ab, wenn man die Option einschaltet, nie beim Start und nie mitten in einem Fehler; ohne Erlaubnis steht ein Fehler nur im Panel. |
| Sprache | System, Deutsch oder English. „System“ nimmt die erste Sprache aus der Liste der bevorzugten Sprachen (Systemeinstellungen → Allgemein → Sprache & Region), für die es ein Spracherkennungsmodell gibt, und zeigt sie an, z. B. „System (Englisch)“. Die Region allein schaltet die Sprache nie um: Bei englischem macOS mit Region Deutschland gibt es den Knopf „Region Deutschland: Deutsch verwenden“. Fehlt ein Modell, steht „Modell nicht installiert“ dahinter; der Status des aktiven Modells steht darunter, mit **Laden** bzw. **Erneut versuchen**. Mikrofon: Automatisch (eingebautes bevorzugt) oder ein festes Gerät; ein abgestecktes Gerät steht als „(nicht verbunden)“ in der Liste, virtuelle Geräte (Teams, Zoom, Aggregate) in einem eigenen Abschnitt. Bluetooth-Mikros wie AirPods werden nie automatisch gewählt, weil sie sonst auf das schlechtere HFP-Profil umschalten. |
| Korrektur | Textkorrektur (Apple Intelligence, Claude CLI, Codex CLI, Aus) und Meeting-Zusammenfassung („Wie Textkorrektur“ oder eigener Provider), Modell für die CLI-Provider, Zeitlimit. **Jetzt testen** schickt einen Beispieltext durch Wörterbuch und Korrektur und zeigt Ergebnis und Dauer oder den Grund, warum der Rohtext bliebe. Nichts wird eingefügt. Bei Claude und Codex gehen wie beim Diktat der Beispieltext und die Wörterbuch-Begriffe an die CLI. |
| Wörterbuch | Liste der Begriffe aus `vocabulary.txt`: hinzufügen, bearbeiten (Doppelklick), entfernen, per Ziehen umsortieren oder A–Z sortieren, **Im Editor öffnen**. Siehe [Wörterbuch](#wörterbuch). |
| Verlauf | Verlauf speichern an/aus, Anzahl (5, 10, 20, 50), wie viele gespeichert sind, **Löschen…**. |
| Berechtigungen | Mikrofon, Bedienungshilfen, Systemaudio-Aufnahme und Mitteilungen mit Status und Knopf zum Erteilen bzw. in die Systemeinstellungen. Systemaudio lässt sich nicht abfragen; die App warnt, wenn ein Meeting 30 Sekunden lang nichts hört. Der Status aktualisiert sich, wenn man aus den Systemeinstellungen zurückkommt. |
| Über | Version, **Meetings-Ordner öffnen**, **Log öffnen**, Projektseite. |

## Einstellungen

`~/Library/Application Support/trace-mem/settings.json`, wird von der App geschrieben:

```json
{
  "provider": "apple",
  "summaryProvider": null,
  "model": null,
  "hotkey": { "keyCode": 61, "modifiers": 0, "isModifierKey": true, "mode": "hold" },
  "locale": null,
  "cleanupTimeoutMs": 3000,
  "inputDeviceUID": null,
  "inputDeviceName": null,
  "feedbackSounds": false,
  "errorNotifications": false,
  "historyEnabled": true,
  "historyLimit": 20
}
```

- `provider`: `apple` (Standard), `claude`, `codex` oder `none`. `model` gilt nur für die CLI-Provider.
- `summaryProvider`: Provider für die Meeting-Zusammenfassung, `null` = wie `provider`. Praktisch: Cleanup on-device, Zusammenfassung über Claude.
- `cleanupTimeoutMs`: gilt für Apple. CLI-Provider brauchen Prozessstart plus Netz und bekommen mindestens 15 s.
- `locale`: z. B. `de-DE` oder `en-US`. `null` = „System“: erste bevorzugte Sprache mit Spracherkennungsmodell.
- `hotkey.keyCode`: macOS Virtual Keycode, `modifiers`: CGEventFlags-Maske.
- `inputDeviceUID`: `uniqueID` eines Audio-Eingabegeräts. `null` nimmt das eingebaute Mikrofon, sonst den System-Standard. `inputDeviceName` merkt sich nur den Namen für die Anzeige, wenn das Gerät abgesteckt ist.
- `feedbackSounds`, `errorNotifications`: Töne bei Start/Stopp und Mitteilung bei Fehlern, Standard `false`.
- `historyEnabled`: Verlauf „Letzte Diktate“ in `history.json`, Standard `true`. `false` löscht die Datei und speichert nichts mehr.
- `historyLimit`: wie viele Diktate der Verlauf behält, 1 bis 50, Standard 20. Ein kleinerer Wert löscht die ältesten sofort.

Alles davon lässt sich im Einstellungsfenster ändern, die Datei bleibt das Format. Sie wird Feld für Feld gelesen: Fehlt ein Feld (ältere Datei), gilt sein Standardwert, alle anderen bleiben erhalten. Ein ungültiger Wert fällt allein auf den Standard zurück und wird in der Statuszeile genannt. Lesen und das Öffnen des Fensters schreiben nie; gespeichert wird nur, wenn sich ein Wert wirklich ändert. Ein Speicherfehler steht in der Statuszeile und oben im Einstellungsfenster. Ist die Datei gar nicht lesbar, sichert die App sie vor dem ersten Speichern als `settings.json.broken`.

## Wörterbuch

Apples `SpeechTranscriber` kennt keine Projektbegriffe und nimmt auch keine Vokabelliste an (das kann nur der ältere `DictationTranscriber`, der im Test deutlich schlechter erkannte). Deshalb korrigiert trace-mem den erkannten Text nach der Transkription.

`~/Library/Application Support/trace-mem/vocabulary.txt`, ein Begriff pro Zeile, `#` für Kommentare. Änderungen gelten ab dem nächsten Diktat, ohne Neustart. Bearbeiten im Einstellungsfenster unter **Wörterbuch** oder in jedem Texteditor. Das Fenster ändert nur die Zeilen, die man bearbeitet: Kommentare, Leerzeilen und die übrigen Einträge bleiben, wie sie sind. Hat ein Editor die Datei inzwischen geändert, überschreibt das Fenster sie nicht, sondern lädt sie neu und bittet, die Änderung zu wiederholen.

```
Kubernetes
# optional: hartnäckige Fehlerkennungen nach dem Doppelpunkt, kommagetrennt
Clintview: Clinvef, Klint wju
```

- Getrennt erkannte Begriffe ("Clint View", "Clint-View") und abweichende Groß-/Kleinschreibung werden immer ersetzt.
- Leicht falsch erkannte Schreibweisen werden ab 7 Buchstaben ersetzt (1 Abweichung, ab 9 Buchstaben 2), kürzere Begriffe nur exakt. Gebeugte Formen ("Clintviews") und Wörter über Satzzeichen hinweg bleiben unangetastet.
- Die Korrektur läuft vor dem Cleanup, greift also auch mit Provider "Aus" oder wenn der Cleanup scheitert.
- Ist ein Cleanup-Provider aktiv, bekommt das Sprachmodell die Begriffsliste und ersetzt auch stärker verhörte Varianten ("Clintweef").

## Aufbau

```
Sources/TraceMem/
  main.swift              NSApplication ohne Dock-Icon (LSUIElement)
  AppDelegate.swift       Menubar-Menü aufbauen, Status rendern, Menüaktionen an den AppController
  AppController.swift     Ablauf und Zustand ohne UI: Diktat, Meeting, Status, Hotkey-Matcher, Hotkey-Fenster; Ports als Protokolle
  SystemEnvironment.swift echte Seiteneffekte für den Controller: Wörterbuch, Cleanup, Einfügen, Settings speichern, Töne, Mitteilungen, Log
  Permissions.swift       Mikrofon + Bedienungshilfen prüfen/anfordern, Settings-Links
  Settings.swift          Codable-Settings, JSON-Persistenz
  HotkeyMatcher.swift     reine Zustandsmaschine: Event → start/stop/none, testbar
  HotkeyTap.swift         CGEvent-Tap, reicht Tastenevents weiter, re-enabled sich bei Timeout
  HotkeyCapture.swift     Zustandsmaschine für "Taste drücken", Anzeigenamen
  HotkeyCapturePanel.swift Fenster für die Hotkey-Aufnahme (lokaler NSEvent-Monitor)
  Dictation.swift         Mikrofon → SpeechAnalyzer → Text, Asset-Download
  IndicatorPanel.swift    Aufnahme-HUD: Gerätefront mit Zustand, Laufzeit, Equalizer und zweizeiligem Zwischentext
  IndicatorState.swift    HUD-Zustände (Aufnahme … Eingefügt/Fehler) und Textausschnitt, testbar
  EqualizerView.swift     Retro-LED-Equalizer (Core Animation), wiederverwendbar
  Spectrum.swift          FFT (vDSP) → Frequenzbänder, Taktung, Pegel-Ballistik, testbar
  SpectrumFeed+PCM.swift  liest Samples aus AVAudioPCMBuffer für das Spektrum
  Injector.swift          Pasteboard-Snapshot, Ziel-Prüfung (Accessibility), ⌘V, Restore
  PasteTarget.swift       Regeln, wann ⌘V sicher ins Leere ginge, testbar
  DictationHistory.swift  Verlauf der letzten Diktate (Anzahl einstellbar), history.json mit Rechten 0600, testbar
  SpeechLanguage.swift    Wahl der Sprache für „System“ aus den bevorzugten Sprachen, Regions-Hinweis, testbar
  MicSelection.swift      Mikrofonwahl: Nutzer → eingebaut → Standard
  Cleanup.swift           Text-Cleanup und Meeting-Zusammenfassung: Apple FoundationModels / claude / codex
  Summarizer.swift        Zusammenfassung langer Meetings in Teilen (Map-Reduce), Prompts je Sprache, testbar
  Vocabulary.swift        Wörterbuch: vocabulary.txt parsen, Fehlerkennungen durch Begriffe ersetzen
  VocabularyDocument.swift vocabulary.txt zeilengenau bearbeiten (Kommentare bleiben), Schreiben nur ohne fremde Änderung, testbar
  SettingsModel.swift     View-Model des Einstellungsfensters ohne AppKit: Bindings auf AppController und Settings, testbar
  SettingsWindow.swift    Einstellungsfenster: NSWindow mit Symbolleisten-Tabs, SwiftUI-Bereiche
  SettingsViews.swift     SwiftUI-Bereiche Allgemein, Sprache, Korrektur, Wörterbuch, Verlauf, Berechtigungen, Über
  SystemEnvironment+Settings.swift Geräte, Berechtigungen, Wörterbuch-Datei und Ordner für das Einstellungsfenster
  SystemAudioTap.swift    Core Audio Process Tap → PCM-Chunks
  MeetingSession.swift    Mikrofon + System-Tap → zwei Transcriber → TranscriptWriter
  MeetingClock.swift      Host-Zeit pro Quelle, Zeitachse über Lücken, Stille-Erkennung, testbar
  MeetingMeter.swift      Spektrum je Meeting-Quelle im eigenen Actor (nicht auf dem Main Actor)
  MeetingPanel.swift      schwebendes Meeting-Panel: Laufzeit, zwei Equalizer, Stopp, Zusammenfassung, Datei öffnen
  MeetingPanelState.swift Panel-Zustände, Stille-Hinweise, Platzierung auf dem Bildschirm, testbar
  TranscriptWriter.swift  chronologisches, inkrementelles Markdown mit Absatz pro Sprecherwechsel
  Diag.swift              Log nach ~/Library/Logs/trace-mem.log und Unified Logging
Tests/TraceMemTests/      Controller-Abläufe mit Fakes, Matcher, Capture, Settings, Pasteboard, Cleanup, Vocabulary, TranscriptWriter, Buffer-Copy
Resources/Info.plist      Bundle-ID dev.theinemann.trace-mem, Usage-Descriptions
Resources/AppIcon.icns    App-Icon, erzeugt von scripts/make-icon.swift
scripts/bundle.sh         swift build → .app → codesign
scripts/run.sh            bundle + open
scripts/make-icon.swift   rendert das Icon neu (swift scripts/make-icon.swift, dann iconutil)
scripts/release.sh        Tag, GitHub-Release, Cask-Bump
packaging/trace-mem.rb    Homebrew-Cask
SPEC.md                   Ziel, Constraints, Interfaces, Invarianten, Tasks, Bugs
```

Die Logik, die sich ohne Hardware testen lässt (Hotkey-Matching, Capture, Settings, Pasteboard), ist von AppKit getrennt und hat Unit-Tests. Der Rest wird manuell getestet.

## Entwicklung

`SPEC.md` ist die Quelle für Anforderungen. Sie ist in einer verdichteten Notation geschrieben (§G Ziel, §C Constraints, §I Interfaces, §V Invarianten, §T Tasks mit Status, §B Bugs). Jede Aufgabe wird gegen die zitierten Invarianten gebaut und einzeln committed. Bugs bekommen einen Eintrag in §B und, wenn sinnvoll, eine neue Invariante in §V.

Logs: `~/Library/Logs/trace-mem.log` (Klartext, für Fehlerberichte) und Unified Logging unter dem Subsystem `dev.theinemann.trace-mem`. Das Log enthält keine Transkript- oder Diktattexte, nur Zustände, Zeiten und Längen. Ab 1 MB wird es nach `trace-mem.log.1` verschoben.

## Release

```bash
scripts/release.sh 0.2.0 [../homebrew-tap]
```

Läuft nur auf sauberem, mit `origin/main` synchronem `main`. Schritte: Tests, Release-Build mit Version im Info.plist, Zip, Git-Tag, GitHub-Release mit generierten Notes, Cask-Bump in `packaging/trace-mem.rb`, Kopie nach `<tap>/Casks/` und Push. Der Tap ist das Repo `t1mdotcom/homebrew-tap`.

Release-Builds laufen lokal, weil GitHub-Runner noch kein Xcode 27 haben. Notarisierung fehlt, dafür wäre eine Apple Developer ID nötig. Dann nur die Signing-Identität in `scripts/bundle.sh` tauschen.

## Nicht im Umfang

Cloud-STT, Whisper, Sprecher-Diarization innerhalb einer Audioquelle, App-Store-Vertrieb, andere Plattformen.
