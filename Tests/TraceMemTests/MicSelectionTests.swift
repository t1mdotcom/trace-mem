import Testing
@testable import TraceMem

private let builtIn = MicInfo(uid: "b", name: "MacBook Pro Mikrofon", isBuiltIn: true)
private let airpods = MicInfo(uid: "a", name: "AirPods", isBuiltIn: false)

@Test func prefersBuiltInWhenNoChoice() {
    #expect(MicSelection.pick(preferredUID: nil, from: [airpods, builtIn]) == builtIn)
}

@Test func honorsUserChoice() {
    #expect(MicSelection.pick(preferredUID: "a", from: [airpods, builtIn]) == airpods)
}

@Test func fallsBackWhenChoiceMissing() {
    #expect(MicSelection.pick(preferredUID: "gone", from: [airpods]) == airpods)
    #expect(MicSelection.pick(preferredUID: nil, from: []) == nil)
}

/// O7: unplugged choice stays visible and checked; virtual devices come last.
@Test func menuShowsMissingChoiceAndSeparatesVirtual() {
    let teams = MicInfo(uid: "t", name: "Teams Audio", isBuiltIn: false, isVirtual: true)
    let entries = MicSelection.menuEntries(devices: [teams, builtIn], selectedUID: "usb", selectedName: "USB-Interface")
    #expect(entries.map(\.title) == ["MacBook Pro Mikrofon", "USB-Interface (nicht verbunden)", "Teams Audio"])
    #expect(entries.map(\.isSelected) == [false, true, false])
    #expect(entries.map(\.isVirtual) == [false, false, true])

    let connected = MicSelection.menuEntries(devices: [builtIn, airpods], selectedUID: "a", selectedName: "AirPods")
    #expect(connected.map(\.title) == ["MacBook Pro Mikrofon", "AirPods"])
    #expect(connected.map(\.isSelected) == [false, true])
}
