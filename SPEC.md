# trace-mem — SPEC

## §G Goal

macOS-native voice input à la Wispr Flow. Hold hotkey → speak → text lands in focused app. Phase 2: meeting transcription (mic + system audio) → Markdown.

## §C Constraints

- Target: macOS ≥ 27, arm64 (`CaptureInputSequenceProvider` needs 27). Dev box: macOS 27, Xcode 27.0 beta @ `/Applications/Xcode-beta.app`, Swift 6.4. `xcode-select` currently → CLT ∴ scripts set `DEVELOPER_DIR` explicitly | user runs `sudo xcode-select -s /Applications/Xcode-beta.app`.
- STT ! on-device: Apple Speech `SpeechAnalyzer` + `SpeechTranscriber`. ⊥ Whisper, ⊥ cloud STT. Reason: Claude/Codex subs have no STT API.
- STT bias: `SpeechTranscriber` ⊥ `AnalysisContext.contextualStrings` (only `DictationTranscriber`; measured 2026-10-05 on `say -v Anna` samples: worse base accuracy, ⊥ punctuation, vocab hit 1/4) ∴ custom vocab = post-STT text correction, keep `SpeechTranscriber`.
- LLM cleanup ? optional. Providers: `apple` (FoundationModels `LanguageModelSession`, on-device, **default**) | `claude` (subprocess `claude -p --model haiku`) | `codex` (subprocess `codex exec`) | `none`. CLI providers use existing sub login. ⊥ API keys in app.
- Build: SwiftPM package (`Package.swift`, openable in Xcode directly) + `scripts/bundle.sh` → `.app` w/ Info.plist, ad-hoc codesign. ⊥ `.xcodeproj` (SwiftPM suffices; Xcode = editor/debugger).
- Menubar app (`NSStatusItem`), `LSUIElement=true`, ⊥ dock icon, ⊥ main window in v1.
- Langs: de + en. Locale auto | setting.
- Out of scope: diarization, custom vocab UI, App Store, Windows/Linux. Notarization ? later (needs Developer ID; swap signing identity only).
- Distribution: GitHub Releases + Homebrew cask. Repo public since 2026-09-11 → ⊥ secrets in tree/history. Release build local (signing identity + tap push). CI: GH Actions runner label `xcode-27` (macOS 27, Xcode 27.x, GA 2026-10-15) → build + unit tests only.
- Deps: Apple frameworks only (AppKit, Speech, AVFoundation, CoreAudio, FoundationModels, Accelerate (vDSP FFT), QuartzCore, CoreImage (layer blur), UserNotifications). ⊥ SPM deps unless §T says.

## §I Interfaces

- hotkey: user-defined key | modifier (⌥, ⌃, fn, F-keys, any keycode) w/ optional modifier mask. Mode `hold` (press→record, release→stop) | `toggle` (press→start if app ⊥ recording, else stop). Modifier-only binding + other key while held → cancel (discard, ⊥ inject). `CGEvent` tap on keyDown/keyUp/flagsChanged. Default until user sets one: right ⌥ hold. ⊥ hardcoded.
- hotkey capture: menu item "Hotkey ändern…" → panel on active Space: current binding as keycaps, "Neue Taste oder Modifier drücken", button "Abbrechen" → next key/modifier event recorded → saved. Esc | Abbrechen | close button cancel.
- inject: `NSPasteboard` set text → `CGEvent` ⌘V → restore prior pasteboard after 200ms.
- cleanup apple: `LanguageModelSession(instructions: prompt).respond(to: raw).content`; `SystemLanguageModel.default.isAvailable` false → V2 fallback + status reason.
- cleanup cmd (claude): `claude -p --model haiku --output-format text <prompt>` w/ raw on stdin → stdout text
- cleanup cmd (codex): `codex exec --skip-git-repo-check --ephemeral --sandbox read-only --color never --ignore-user-config --disable <shell_tool, unified_exec, code_mode_host, apps, plugins, browser_use, in_app_browser, computer_use, view_image, image_generation, hooks, goals> [--model m] "<prompt> + data boundary"`, raw on stdin (codex appends `<stdin>` block; ⊥ argv) → stdout text (verified codex-cli 0.177.4: shell/exec tools gone, code mode fails closed). Residual risk: transcript (meeting "Andere" = foreign speech) may carry prompt injection; codex still lists collaboration tools (sub-agent spawn, same config, fails under `--ephemeral`) → worst case manipulated text|summary, ⊥ file read|cmd observed. Prompt says text = data only.
- cleanup cmd (codex) limits: `--ignore-user-config` drops whole `config.toml` (model, provider, profile, auth method) → `settings.model` nil = codex default model (2026-12-15: `gpt-6.2-sol`, provider openai); set → passed as `--model`. Custom provider | profile from config ⊥ used → codex talks to openai w/ login from `auth.json`; ⊥ such login → exit ≠ 0 → V2 raw text + status line reason. `--disable` names tied to codex-cli 0.177.4: renamed | removed flag → "Unknown feature flag", exit 1 → V2 raw text (status line "Korrektur übersprungen") ∴ codex update can silently turn cleanup into raw text; new tool feature ⊥ in list → not disabled. After codex update: `TRACE_MEM_CLI_TESTS=1 swift test --filter codexProvider` (real CLI, expects cleaned text) + compare `codex features list` w/ `Cleanup.codexDisabledFeatures`.
- cleanup prompt: remove fillers (ähm, also, halt) · fix punctuation · apply spoken cmds ("neuer Absatz"→`\n\n`, "Komma"→`,`, "Punkt"→`.`) · keep language · output text only.
- cleanup prompt (vocab): terms non-empty → append rule "Fachbegriffe exakt so schreiben; ähnlich klingende Wörter/Wortgruppen durch Begriff ersetzen" + term list.
- vocabulary: `~/Library/Application Support/trace-mem/vocabulary.txt`, UTF-8, 1 term/line, `#` comment, optional `Term: variant1, variant2` (known misrecognitions). Read per dictation (edits live, ⊥ restart). Missing file → empty. Menu "Wörterbuch bearbeiten…" → create from template if missing → open in default editor.
- vocab match: key = lowercase, diacritics folded, letters+digits only. Window = 1…4 words joined by whitespace|`-` only. Match: window key = term key | variant key (exact), or fuzzy Levenshtein vs term key ≤ 2 (term key ≥ 9 chars) | ≤ 1 (7–8) | 0 (< 7). Window key = term key + suffix (inflection) → ⊥ fuzzy. Key < 3 chars → ⊥ match (prompt hint only). Overlap → lowest distance, then longest window wins. Replacement = canonical term spelling.
- settings: `~/Library/Application Support/trace-mem/settings.json` → `{provider: "apple"|"claude"|"codex"|"none" (default apple), summaryProvider?: provider, model?: string, hotkey: {keyCode: int, modifiers: int, isModifierKey: bool, mode: "hold"|"toggle"}, locale?: string, cleanupTimeoutMs: 3000, inputDeviceUID?: string, inputDeviceName?: string, feedbackSounds: bool (default false), errorNotifications: bool (default false)}`. Decode per field: missing → default (old files stay valid), invalid → default + status line. Unknown keys ignored.
- indicator: floating `NSPanel` bottom-center, non-activating, ignores mouse, ⊥ window shadow. Own dark "device front" (violet-black, magenta rim + glow), `darkAqua`, same in light|dark mode. Auto Layout: header [state LED · state title (SF Mono, uppercase) · timecode `mm:ss` (SF Mono) | note] · `EqualizerView` · transcript 2 lines fixed height, centered, newest words shown (`TextTail`, "…" prefix at word start). States (`IndicatorState`): `listening` "AUFNAHME" (placeholder "Sprich jetzt") · `transcribing` "TRANSKRIBIERE" · `cleanup` "KORRIGIERE" · `pasted(note?)` "EINGEFÜGT" (final text + note e.g. "Korrektur übersprungen: Timeout") · `empty` "NICHTS ERKANNT" · `blocked(reason)` "GESPERRT" · `failed(reason)` "FEHLER". Linger then self-hide: pasted 1.2 s, empty 1.6 s, blocked|failed 3.5 s. Fade in 0.16 s, out 0.22 s. Feedback sounds: start "Tink", stop "Pop", volume 0.25. Error notification: `UNUserNotificationCenter`, title "trace-mem", body = reason; permission status read from system (⊥ prompt) on menu switch-on + before each notification ∴ change in System Settings counts w/o restart, prompt per V30, ≤ 1 prompt per launch; process w/o bundle id → ⊥ `UNUserNotificationCenter` call.
- equalizer: `EqualizerView` (AppKit, reusable: HUD, meeting panel Ich/Andere) · style "Retro-LED": `bandCount` 36 narrow bars × 12 stacked segments, magenta → pink per segment, unlit segments faint, glow (layer shadow), peak segment per bar (hold 0.5 s, then falls 1.1/s), mirrored copy below baseline faded 0.45 → 0 + blur 1.2 · rest = 1 low segment per bar · `start(reduceMotion:source:)` → `CADisplayLink` 30–60 fps (Reduce Motion 4–10 fps, ⊥ smoothing) · `stop()` → bars fall, link ends at rest · `reset()` → rest, ⊥ link. Per frame only `instanceCount` + peak y change (`CAReplicatorLayer` per bar).
- spectrum: `SpectrumAnalyzer` (pure, vDSP) mono samples → 36 log bands 80 Hz–8 kHz (clamped to Nyquist), FFT 1024 (≤ 24 kHz) | 2048, Hann, hop = FFT/2, peak power per band → dBFS + 3 dB/oct tilt → map −72…−18 dB → 0…1. `SpectrumFeed` (`@MainActor`) queues frames (≤ 6), hands 1 per hop at real-time rate via `levels(at:)`, ⊥ audio > 3 hops → zeros. `MeterBallistics`: attack 25 ms, release 220 ms, peak hold. Input: dictation pump reads `AnalyzerInput.buffer` (float | int16, first channel), input passed on unchanged. `buffer` deprecated in macOS 27 w/o sample-level replacement, read only via `PCMBufferCarrier`; property removed by Apple → build breaks ∴ remove equalizer input path (`spectrum.ingest` in pump + `PCMBufferCarrier`) | switch to replacement API.
- menubar menu: status line (phase | "Blockiert – reason" | phase – notice) · Meeting aufnehmen/beenden ─ Hotkey ändern… (shows current binding) · Modus hold/toggle · Sprache ("System (<Sprache>)" | Deutsch | English) · Mikrofon submenu (Automatisch, physical devices, chosen-but-missing as "<name> (nicht verbunden)" checked, section "Virtuelle Geräte"; rebuilt on open) · Textkorrektur provider · Meeting-Zusammenfassung provider · Wörterbuch bearbeiten… · Töne bei Start und Stopp (checkmark) · Mitteilung bei Fehlern (checkmark) ─ permissions w/ checkmark + fix link, Systemaudio-Freigabe as plain link ─ Meetings-Ordner öffnen · Log öffnen ─ version (disabled) · Beenden. UI text German, ⊥ "Cleanup".
- meeting out (P2): `~/Documents/trace-mem/<YYYY-MM-DD_HH-mm>.md`, name taken → `<…>_2.md`, `_3`… → frontmatter `{start, end, duration}` + lines `[HH:MM:SS] Ich|Andere: text` + `## Zusammenfassung` ? if cleanup provider set.
- system audio (P2): `CATapDescription` process tap (all processes, stereo mix) → `AVAudioEngine`-free `AudioUnit` HAL input → PCM buffer stream.
- log: `~/Library/Logs/trace-mem.log` (`Diag`) + unified log. Size > 1 MB → move to `trace-mem.log.1` (older dropped). Content: states, timings, lengths, errors only.
- cmd: `scripts/bundle.sh` → `build/trace-mem.app` (uses `DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer` if `xcode-select -p` is CLT); stdout also carries `swift build` log, last line = app path ∴ callers `| tail -1`; `scripts/run.sh` → bundle + open.
- release: `scripts/release.sh <semver>` → `swift test` · release bundle w/ `VERSION` in plist · `build/trace-mem-<v>.zip` (ditto) · tag `v<v>` · `gh release create` w/ notes · bump `packaging/trace-mem.rb` (version, sha256) · push cask to tap repo `t1mdotcom/homebrew-tap` (`Casks/trace-mem.rb`).
- install: `brew install --cask t1mdotcom/tap/trace-mem`. Not notarized → caveats: Settings → Privacy & Security → "Open Anyway" | `xattr -dr com.apple.quarantine` | `brew install --no-quarantine`. ⊥ right-click open (dead since macOS 15). Cask `depends_on macos: :golden_gate` (= macOS 27, symbol form = minimum; string form `">= :x"` deprecated).
- Info.plist keys ! `NSMicrophoneUsageDescription`, `NSSpeechRecognitionUsageDescription`, `LSUIElement`, `NSAudioCaptureUsageDescription` (P2).
- controller: `AppController` (AppKit-free) owns flow + state: `status: AppStatus`, `settings` (save via env), `HotkeyMatcher`, dictation/meeting/capture flows. Ports (protocols, `@MainActor`): `DictationEngine` (`Dictation`) · `MeetingRecorder` (`MeetingSession`) · `RecordingIndicator` (`IndicatorPanel`: `show(IndicatorState)`, `update(text:)`, `hide()`) · `HotkeyEventSource` (`HotkeyTap`, raw events → `onEvent`) · `HotkeyCaptureUI` (`HotkeyCapturePanel`) · `AppEnvironment` (`SystemEnvironment`: locale, vocabulary, cleanup, paste, open, settings save, `play(SoundCue)`, `currentNotificationPermission()` async (undetermined | granted | denied, fresh each call), `requestNotificationPermission()`, `notifyError`, log). `AppDelegate` = build menu, render on `onChange`, forward menu actions, wire `SpectrumFeed` into `Dictation` + `IndicatorPanel` (levels bypass controller). `settle()` awaits running flows (tests).
- ci: `.github/workflows/ci.yml`, `runs-on: xcode-27`, on push `main` | pull_request → `swift build` · `swift test`. ⊥ bundle, sign, release, opt-in CLI tests.

## §V Invariants

- V1: audio bytes ⊥ leave device. Only text → `claude`/`codex` CLI stdin/argv.
- V2: cleanup fail | timeout (≥ `cleanupTimeoutMs`) → inject raw transcript. Raw text ⊥ lost.
- V3: ∀ inject → prior pasteboard contents restored after paste.
- V4: missing permission (mic, speech, accessibility, audio capture) → menubar icon state + menu item w/ fix link. ⊥ silent fail.
- V5: hotkey release during transcription → still finalize + inject. ⊥ dropped utterance.
- V6: STT model download (`AssetInventory`) triggered on first launch, progress visible in menu. Recording blocked w/ visible reason until installed.
- V7: cleanup output empty | > 3× raw length → treat as fail → V2.
- V8: hotkey tap lost (`CGEvent` tap disabled by system) → auto re-enable + log.
- V9: P2 meeting file written incrementally (append per final segment). Crash ⊥ lose transcript so far.
- V10: P2 mic + system stream timestamps from same monotonic clock; merge order by start time.
- V11: single recording session at a time. Hotkey ignored while meeting mode active.
- V12: hotkey capture ⊥ accepts bare Esc, ⌘Q, ⌘W (system-critical). Rejected → panel shows reason.
- V15: mic input = user-selected device (`inputDeviceUID`) | built-in mic | system default, in that order. Bluetooth mic ⊥ auto-picked (avoids A2DP→HFP downgrade).
- V16: ∀ audio buffer copy → sample data preserved (unit test w/ synthetic AudioBufferList, non-zero peak).
- V14: release ⊥ from dirty tree | non-main branch. Tag, zip, cask sha ! consistent for same version.
- V13: hotkey event consumed (⊥ passed to focused app) only when binding matched. All other events pass through untouched.
- V17: dictation raw → vocab correction before cleanup ∴ V2 fallback & provider `none` still corrected. ⊥ matching window → text unchanged.
- V18: vocabulary file unreadable (≠ missing) → status line reason, dictation continues uncorrected. ⊥ blocked, ⊥ silent.
- V19: started action fails (aufnahme, transkription, meeting, cleanup) → reason in status line + icon, phase → idle, next hotkey press | meeting start works. Only blockers stop start: missing permission (V4) | STT model not installed (V6). Failed model install → retried on next hotkey press | meeting start.
- V20: modifier-only binding held + other key down → recording cancelled (⊥ inject), key event passes through (V13). Release after cancel ⊥ stop.
- V21: toggle press → start|stop from app recording state, ⊥ own counter in matcher ∴ rejected start (blocked, meeting) ⊥ desync.
- V22: hotkey capture panel ends any way (captured, Esc, Abbrechen, close button) → local key monitor removed + callback exactly once ∴ global hotkey re-enabled. ⊥ stray capture after close.
- V23: meeting file ⊥ overwrites existing file (unique name + exclusive create).
- V24: settings load ⊥ writes. Missing | invalid field → that field default, rest kept. Unparseable file → defaults + status line reason + copied to `settings.json.broken` before first save. Save fail → status line reason. ⊥ `try?` on save.
- V25: log (file + unified) ⊥ transcript | dictation text. CLI stderr → only lines starting like error (`error:`, `error `, `fatal`) & ⊥ verbatim in sent text, else exit code only (allow list, ⊥ echo filter). Segments → speaker, time, char count. Log file bounded (rotation).
- V26: flow + state logic (dictation start/stop/cancel, meeting start/stop, `AppStatus` changes, hotkey matcher ↔ app state, capture window lifecycle, settings save errors) ! in `AppController`; controller ⊥ import AppKit/Speech/AVFoundation, reaches hardware/UI/files only via ports ∴ ∀ flow + regression (B4, B6, B7) has controller test w/ fakes. Controller tests ⊥ touch mic, tap, pasteboard, windows, user files.
- V27: spectrum ⊥ alters audio to transcriber (read-only tap, V1). FFT only per incoming recording buffer; display link only between `EqualizerView.start` and end of fall-off after `stop` ∴ ⊥ recording → ⊥ FFT, ⊥ timer, ⊥ display link. Budget: HUD + FFT ≤ ~3 % CPU while recording (harness measurement in PR).
- V28: ∀ hotkey press answered on HUD, ⊥ menu needed: start → `listening` → release → `transcribing` → (`cleanup` if provider ≠ none & text) → `pasted(note)` | `empty`; ∀ failure (`fail()`, incl. meeting) → `failed(reason)` + notification if `errorNotifications` & permission granted; press while blocker → `blocked(reason)`; key-combo cancel (V20) → hide, ⊥ linger; press during meeting (V11) → ⊥ HUD. Failed start ⊥ followed by `empty`. Transcript stays visible through `cleanup` (O3). Sounds start|stop only if `feedbackSounds`. VoiceOver announcement per state change (O10). Next press during linger → fresh `listening`.
- V29: Reduce Motion (`accessibilityDisplayShouldReduceMotion`) → ⊥ fades, ⊥ smoothing, ⊥ falling peaks; equalizer shows plain levels ≤ 10 fps.
- V30: notification permission prompt only when user switches `errorNotifications` on (menu | later settings window) while permission undetermined. ⊥ at launch, ⊥ inside `fail()`, ⊥ after paste | meeting. Failure while permission ⊥ granted (undetermined | denied) → HUD only. Permission ⊥ cached: re-read on each switch-on + each `fail()` notification.

## §T Tasks

id|status|task|cites
T1|x|SwiftPM pkg `trace-mem`, executable target, `scripts/bundle.sh` w/ Info.plist + ad-hoc sign, `scripts/run.sh`|§C,I.cmd
T2|x|Menubar app skeleton: `NSStatusItem`, menu w/ status + quit, `LSUIElement`|I.menubar
T3|x|Permissions module: check/request mic, speech, accessibility; menu shows state + settings links|V4
T4|x|Hotkey: `CGEvent` tap keyDown/keyUp/flagsChanged, match against settings binding, hold + toggle mode → start/stop callbacks, re-enable on timeout|I.hotkey,V8,V13
T5|x|Audio capture: `CaptureInputSequenceProvider.providerWithSession(from: mic)` (Speech fw, macOS 27 SDK) wrapped in own `AsyncStream<AnalyzerInput>` for controlled end-of-input; level via `AVCaptureAudioChannel.averagePowerLevel`|V1
T6|x|STT: `SpeechAnalyzer` + `SpeechTranscriber`, locale de/en, asset install w/ progress, partial + final results stream|V6,V1
T7|x|Indicator panel: floating `NSPanel`, level + partial text, show on record, hide after inject|I.indicator
T8|x|Inject: pasteboard save → set → ⌘V via `CGEvent` → restore|I.inject,V3
T9|x|End-to-end wire: hold → record → release → finalize → inject raw. Manual test in TextEdit + Claude Code terminal|V5,V11
T10|x|Settings: load/save json, defaults, provider/model/hotkey/locale|I.settings
T11|x|Cleanup: providers apple (FoundationModels) / claude / codex via `Process`, shared prompt, timeout, sanity check, fallback raw|I.cleanup,V2,V7
T12|x|Menu: provider picker (apple/claude/codex/aus), status per phase|I.menubar
T12a|x|Hotkey capture panel: "Taste drücken", record next key/modifier, validate, save to settings, live re-bind|I.hotkey capture,V12
T13|x|Self-check: `swift test` → cleanup fallback logic (timeout, empty, oversize), pasteboard restore, hotkey matcher (modifier-only, key+mods, toggle state machine)|V2,V3,V7,V13
T14|x|P2: system audio tap via `CATapDescription` → PCM stream, `NSAudioCaptureUsageDescription`|I.system audio,V1
T15|x|P2: meeting mode: menu start/stop, 2× `SpeechTranscriber` (mic, system), merge by timestamp, labels Ich/Andere|V10,V11
T17|x|Release: `scripts/release.sh`, `VERSION` env in bundle.sh, `packaging/trace-mem.rb` cask, README install section|I.release,I.install,V14
T18|x|Tap repo `t1mdotcom/homebrew-tap` public w/ `Casks/trace-mem.rb`; first release v0.1.0; verify `brew install --cask`|I.install
T16|x|P2: incremental Markdown writer to `~/Documents/trace-mem/`, frontmatter, ? summary via cleanup provider|I.meeting out,V9
T19|x|Vocabulary: parse `vocabulary.txt`, matcher, apply to raw before cleanup, terms → cleanup prompt, menu "Wörterbuch bearbeiten…", tests|I.vocabulary,I.vocab match,I.cleanup prompt (vocab),V2,V17,V18
T20|x|Status model `AppStatus` (phase, notice, blockers permission/model) replaces `.blocked`-on-error; model install retry on hotkey; tests|V4,V6,V11,V19
T25|x|Matcher: modifier-only + key → `.cancel` (`Dictation.cancel`, ⊥ inject), toggle from app state, `reset()` on tap stop; tests|I.hotkey,V13,V20,V21
T21|x|Hotkey capture panel: close button + Abbrechen end capture, keycaps of current binding, `.moveToActiveSpace`; tests|I.hotkey capture,V12,V22
T22|x|Codex provider: drop removed `--quiet`, add `--skip-git-repo-check` (cwd `/`), `--ephemeral`, read-only sandbox; opt-in CLI test `TRACE_MEM_CLI_TESTS=1`|I.cleanup cmd (codex),V2
T23|x|Data loss: unique meeting filename + `.withoutOverwriting`, settings per-field decode + `Loaded.warning` + `.broken` backup, save errors in status line; tests|I.settings,I.meeting out,V9,V23,V24
T24|x|Log: meeting segments w/o text, CLI error summary w/o echoed input, rotation at 1 MB → `.1`; tests|I.log,V1,V25
T26|x|Menu polish: grouped order, meeting item on top, "System (<Sprache>)", mic "(nicht verbunden)" + "Virtuelle Geräte" section (`inputDeviceName?`), neutral Systemaudio link, Meetings-Ordner/Log öffnen, version, "Textkorrektur" wording; test mic entries|I.menubar,I.settings,V4,V15
T27|x|Extract flow logic from `AppDelegate` → `AppController` + ports, `HotkeyTap` raw events only, `SystemEnvironment`; controller tests w/ fakes: start→text→paste, cleanup fallback, short press, cancel, error → ready (B4), meeting ⇄ dictation, toggle after rejected start (B6), capture close/capture/reopen (B7), settings save error|I.controller,V5,V11,V17,V18,V19,V20,V21,V22,V24,V26
T28|x|CI workflow on GH `xcode-27` runner: checkout (pinned SHA), toolchain versions, `swift build`, `swift test`; push main + PRs|I.ci,§C
T29|x|Equalizer: `SpectrumBands`/`SpectrumAnalyzer` (vDSP) + `SpectrumFeed` pacing + `MeterBallistics` + `EqualizerView` (replicator segments, peak hold, glow, blurred reflection, Reduce Motion); tests bands, sine peak, chunking, pacing, latency cap, ballistics, peak hold|I.equalizer,I.spectrum,V1,V27
T30|x|HUD redesign + feedback w/o menu: `IndicatorState` + `TextTail`, `IndicatorPanel` device front (Auto Layout, LED, SF Mono timecode, 2-line tail text, fades, VoiceOver), `Dictation` feeds `SpectrumFeed` from pump, controller HUD sequence + blocked press + `fail()` → HUD + notification, sounds, settings `feedbackSounds`/`errorNotifications` + menu toggles; tests HUD sequence, failed short press, blocked, cancel, meeting, sounds, notifications, settings defaults, text tail|I.indicator,I.settings,I.menubar,I.controller,V18,V19,V20,V24,V26,V27,V28,V29
T31|x|Notification permission timing: `AppEnvironment.notificationPermission` + `requestNotificationPermission()`, controller asks only on `errorNotifications` false → true, `fail()` notifies only when granted; `SystemEnvironment` reads status at launch w/o prompt; tests no prompt at launch/failure/paste/meeting, menu switch asks once, denied → HUD only|I.indicator,I.controller,V28,V30

## §B Bugs

id|date|cause|fix
B13|2026-12-15|`notifyError` called `requestAuthorization` inside first `fail()` → system prompt popped up on top of the error HUD (review #5)|V30
B12|2026-12-15|`IndicatorPanel` label `lineBreakMode = .byTruncatingHead` overrides `maximumNumberOfLines = 2` → 1 line only (O2); cleanup replaced transcript w/ "Cleanup…" (O3); errors only in menu status line, hidden menu bar → ⊥ visible (O4)|V28
B11|2026-12-15|`MeetingSession.record` logged every segment w/ text (incl. room talk via mic) → meeting content plaintext in `trace-mem.log`, ⊥ rotation; codex stderr echoes prompt → could reach log via `Failure.process`|V25
B10|2026-12-15|`Settings` synthesized `Decodable`: 1 missing \| invalid field (e.g. file w/o `cleanupTimeoutMs`) → whole file → defaults, ⊥ hint; next menu change overwrote file; save errors swallowed by `try?`|V24
B9|2026-12-15|meeting filename minute precision + `TranscriptWriter.init` atomic write → 2nd meeting same minute overwrote 1st|V23
B8|2026-12-15|`codex exec --quiet` → codex-cli 0.177.4 "unexpected argument"; also ⊥ `--skip-git-repo-check` while app cwd = `/` → "Not inside a trusted directory" → codex cleanup always fell back to raw|I.cleanup cmd (codex)
B7|2026-12-15|capture panel close button skipped callback → global hotkey off until menu opened, local monitor alive → next modifier press in app silently saved as hotkey|V22
B6|2026-12-15|toggle matcher flipped own `isRecording` even when app rejected start; `reset()` never called → 2 presses needed after blocked \| meeting|V21
B5|2026-12-15|modifier-only matcher started on ⌥ down, ⊥ check for combo key → ⌥+L (@), € [ ] { } \| ~ started recording + HUD flash|V20
B4|2026-12-15|`fail()` set `.blocked`, `startRecording` needs `.idle`, only asset download \| meeting stop \| permission fix reset it → 1 error (mic hang, STT error) killed hotkey + meeting start until restart|V19
B3|2026-10-05|`run.sh` captured full `bundle.sh` stdout (incl. `swift build` log) as app path → `open` fails "does not exist"|I.cmd
B2|2026-09-04|`AVAudioPCMBuffer` `mDataByteSize` = 0 until `frameLength` set → memcpy of 0 bytes → tap delivered silence, misdiagnosed as TCC denial|V16
B1|2026-09-04|`AVCaptureDevice.default(for: .audio)` picks AirPods mic → BT switches A2DP→HFP, playback quality drops|V15
