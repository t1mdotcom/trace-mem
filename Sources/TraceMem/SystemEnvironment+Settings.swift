import AVFoundation
import AppKit
import ApplicationServices

/// Real lookups for the settings window (`SettingsModel`) and the menu's file items.
extension SystemEnvironment: SettingsEnvironment {
    static let projectPage = URL(string: "https://github.com/t1mdotcom/trace-mem")!

    var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        guard let build = info?["CFBundleVersion"] as? String, build != version else { return version }
        return "\(version) (\(build))"
    }

    func microphones() -> [MicInfo] { MicSelection.available.map(MicSelection.info) }

    func permissionStates() async -> [PermissionKind: PermissionState] {
        let mic: PermissionState = switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .granted
        case .notDetermined: .notAsked
        default: .denied
        }
        let notifications: PermissionState = switch await currentNotificationPermission() {
        case .granted: .granted
        case .undetermined: .notAsked
        case .denied: .denied
        }
        return [.microphone: mic, .accessibility: AXIsProcessTrusted() ? .granted : .denied,
                .systemAudio: .notQueryable, .notifications: notifications]
    }

    func fixPermission(_ kind: PermissionKind) {
        switch kind {
        case .microphone: Permission.microphone.request()
        case .accessibility: Permission.accessibility.request()
        case .systemAudio: Permission.systemAudio.request()
        case .notifications: // V30: the prompt only comes from switching the option on; here only the pane
            let id = Bundle.main.bundleIdentifier ?? "dev.theinemann.trace-mem"
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)")!)
        }
    }

    func loadVocabularyFile() throws -> VocabularyFile { try VocabularyFile.load() }

    func saveVocabularyFile(_ text: String, replacing loaded: VocabularyFile) throws -> VocabularyFile {
        try VocabularyFile.save(text, replacing: loaded)
    }

    func openVocabularyInEditor() throws {
        let url = Vocabulary.url
        if !FileManager.default.fileExists(atPath: url.path) {
            try Vocabulary.template.write(to: url, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(url)
    }

    func openMeetingsFolder() throws {
        let dir = TranscriptWriter.defaultDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    func openLog() { NSWorkspace.shared.open(Diag.fileURL) }

    func openProjectPage() { NSWorkspace.shared.open(Self.projectPage) }
}
