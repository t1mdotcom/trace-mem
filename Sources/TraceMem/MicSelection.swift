import AVFoundation

struct MicInfo: Equatable, Sendable {
    var uid: String
    var name: String
    var isBuiltIn: Bool
    /// Virtual or aggregate device (Teams, Zoom, Loopback …).
    var isVirtual = false
}

struct MicMenuEntry: Equatable, Sendable {
    var uid: String
    var title: String
    var isSelected: Bool
    var isVirtual: Bool
}

/// V15: user choice → built-in → first available. Pure, tested.
enum MicSelection {
    static func pick(preferredUID: String?, from devices: [MicInfo]) -> MicInfo? {
        if let preferredUID, let d = devices.first(where: { $0.uid == preferredUID }) { return d }
        return devices.first(where: \.isBuiltIn) ?? devices.first
    }

    static var available: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
    }

    static func info(_ d: AVCaptureDevice) -> MicInfo {
        // kAudioDeviceTransportType: 'bltn' built-in; 'virt' virtual, 'grup' aggregate, 'fgrp' auto-aggregate
        let t = d.transportType
        return MicInfo(uid: d.uniqueID, name: d.localizedName, isBuiltIn: t == 0x626C_746E,
                       isVirtual: t == 0x7669_7274 || t == 0x6772_7570 || t == 0x6667_7270)
    }

    /// O7: physical devices first, virtual ones after. A chosen device that is not connected stays listed and
    /// checked as "(nicht verbunden)", so the silent fallback to another mic is visible.
    static func menuEntries(devices: [MicInfo], selectedUID: String?, selectedName: String?) -> [MicMenuEntry] {
        func entry(_ d: MicInfo) -> MicMenuEntry {
            MicMenuEntry(uid: d.uid, title: d.name, isSelected: d.uid == selectedUID, isVirtual: d.isVirtual)
        }
        var entries = devices.filter { !$0.isVirtual }.map(entry)
        if let selectedUID, !devices.contains(where: { $0.uid == selectedUID }) {
            entries.append(MicMenuEntry(uid: selectedUID, title: "\(selectedName ?? "Gewähltes Mikrofon") (nicht verbunden)",
                                        isSelected: true, isVirtual: false))
        }
        return entries + devices.filter(\.isVirtual).map(entry)
    }

    static func device(preferredUID: String?) -> AVCaptureDevice? {
        let devs = available
        guard let chosen = pick(preferredUID: preferredUID, from: devs.map(info)) else { return AVCaptureDevice.default(for: .audio) }
        return devs.first { $0.uniqueID == chosen.uid }
    }
}
