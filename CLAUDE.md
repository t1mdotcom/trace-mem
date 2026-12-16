# trace-mem — Projektregeln für Claude

macOS-Menubar-App (Push-to-talk-Diktat, später Meeting-Transkription). Swift 6, SwiftPM, Apple-Frameworks only.

## Quelle der Wahrheit

`SPEC.md` (Caveman-Notation). Anforderungen, Invarianten (§V), Tasks (§T), Bugs (§B). Änderungen an der Spec nur über den `spec`-Skill, Implementierung über `build`. Der `build`-Skill flippt nur §T-Status.

## Bauen, testen, starten

```bash
swift test                 # Unit-Tests, muss vor jedem Commit grün sein
scripts/bundle.sh debug    # → build/trace-mem.app (signiert mit "trace-mem dev" oder ad-hoc)
scripts/run.sh             # bundle + open; vorher pkill -x trace-mem
```

Kein `.xcodeproj` anlegen. `Package.swift` ist Xcode-fähig.

## Regeln

- Target macOS 27+, Swift Language Mode 6 mit strikter Concurrency. UI-Klassen sind `@MainActor`. Globale C-Konstanten wie `kAXTrustedCheckOptionPrompt` sind nicht concurrency-safe, String-Literal nutzen.
- Reine Logik (Matcher, Capture, Settings, Pasteboard-Snapshot) bleibt AppKit-frei und bekommt einen Test in `Tests/TraceMemTests/`. Hardware-nahes (Tap, Mikrofon, Panel) wird manuell getestet.
- Ablauf- und Zustandslogik (Diktat, Meeting, Status, Hotkey-Matcher, Hotkey-Fenster) gehört in `AppController`, nicht in `AppDelegate` (V26). Der Controller importiert kein AppKit/Speech/AVFoundation und spricht Hardware, UI und Dateien nur über die Ports (`DictationEngine`, `MeetingRecorder`, `RecordingIndicator`, `MeetingIndicator`, `HotkeyEventSource`, `HotkeyCaptureUI`, `AppEnvironment`). Neue Abläufe bekommen einen Test mit Fakes in `AppControllerTests`.
- Neue Einstellungen gehören ins Einstellungsfenster, nicht ins Statusmenü (dort nur Status, Aktionen, schnelle Umschalter). Die Bereiche lesen und ändern nur `SettingsModel` (AppKit-frei, Tests in `SettingsModelTests`); geschrieben wird ausschließlich über `AppController.settings`, das nur bei echter Änderung speichert (V39). Systemabfragen des Fensters laufen über den Port `SettingsEnvironment`. `vocabulary.txt` nur über `VocabularyDocument`/`VocabularyFile` schreiben (V40).
- Keine neuen SPM-Dependencies ohne Eintrag in `SPEC.md §C`.
- Audio verlässt nie das Gerät (V1). Nur Text darf an `claude`/`codex` CLI gehen.
- Bei Fehlern im Controller `fail(grund)` aufrufen (setzt `status.fail`, zeigt den Grund im HUD und optional als Mitteilung, V28), sonst `status.notice`, damit der Grund in der Menü-Statuszeile steht (V4). Blockiert wird nur bei fehlender Berechtigung oder fehlendem Sprachmodell (`status.setBlocker`, V19); ein einzelner Fehler sperrt den Hotkey nie. Kein stilles Fehlschlagen.
- HUD-Zustände laufen nur über `RecordingIndicator.show(IndicatorState)` aus dem Controller; Equalizer und Display-Link nur während einer Aufnahme (V27), bei „Bewegung reduzieren“ keine Animationen (V29). Das Meeting-Panel genauso über `MeetingIndicator.show(MeetingPanelState)`; seine FFT läuft im `SpectrumWorker`-Actor, nicht auf dem Main Actor, und nur solange ein Meeting läuft (V34).
- Deutsch für Nutzertexte in der UI, Englisch für Code, Kommentare und Commit-Subjects. Commit-Body deutsch.

## Signatur und TCC

Nach einem Rebuild verliert eine ad-hoc-signierte App die Bedienungshilfen-Freigabe. `scripts/bundle.sh` nutzt das Zertifikat `trace-mem dev` aus dem Login-Keychain, wenn vorhanden. Hängt die Freigabe trotzdem: `tccutil reset Accessibility dev.theinemann.trace-mem`.

## Git

GitHub Flow: Feature-Branch von `main`, ein Commit pro abgeschlossener §T-Task (`T<n>: <was>` + zitierte §V). Kein direkter Commit auf `main`. Remote ist GitHub, PR via `gh`.

## Logs und Debugging

- `~/Library/Logs/trace-mem.log` über `Diag.log`/`Diag.error`. `log show` liefert für diesen Prozess oft nichts, die Datei ist verlässlich.
- Meeting-Modus per Shell umschalten: `notifyutil -p dev.theinemann.trace-mem.meeting`. Test-Audio: `say -v Anna "…"`.
- Stille vom System-Tap heißt entweder fehlende TCC-Freigabe oder ein Kopierfehler (siehe SPEC §B B2). Erst `SystemAudioTapTests` laufen lassen.
