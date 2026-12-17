import AppKit
import Carbon.HIToolbox
import Testing
@testable import Underlay

private let h = UInt16(kVK_ANSI_H)

@Test func practiceRequiresTheSwitchChordAndRelease() {
    var state = ShortcutPractice.State()
    let modifiers = ShortcutPractice.modifiers
    for missing in [NSEvent.ModifierFlags.option, .command, .control] {
        state.update(modifiers.subtracting(missing), key: h)
        #expect(!state.recognized)
    }
    state.update(modifiers, key: UInt16(kVK_ANSI_Q))
    state.update(modifiers.union(.shift), key: h)
    state.update(modifiers, key: h, repeating: true)
    #expect(!state.recognized)
    state.update(modifiers)
    #expect(state.held == modifiers && !state.recognized)
    state.update(modifiers.union(.capsLock), key: h)
    #expect(state.recognized && !state.released)
    state.update(.control)
    #expect(!state.released)
    state.update([])
    #expect(state.released)
}

@Test @MainActor func onboardingRunsOnceWithoutRequiringAccess() throws {
    let suite = "underlay-practice-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = LibraryModel()
    model.readAccess = { RequiredAccess(keys: false, microphone: .notDetermined, camera: .notDetermined) }
    model.refreshAccess()
    model.beginOnboarding(defaults: defaults)
    let session = try #require(model.practice)
    model.showSettings(.general)
    #expect(model.pane == .machine && !model.canOpenPicker)
    model.finishPractice(session, success: false, defaults: defaults)
    #expect(model.practice === session)
    session.state.update(ShortcutPractice.modifiers, key: h)
    model.finishPractice(session, success: true, defaults: defaults)
    #expect(model.practice === session)
    model.readAccess = { RequiredAccess(keys: true, microphone: .authorized, camera: .authorized) }
    model.refreshAccess()
    session.state.update(ShortcutPractice.modifiers, key: h)
    session.state.update([])
    model.finishPractice(session, success: true, defaults: defaults)
    #expect(model.practice == nil)
    let reopened = LibraryModel()
    reopened.beginOnboarding(defaults: defaults)
    #expect(reopened.practice == nil)
}

@Test @MainActor func replayPreservesTheRunningMachineAndReturnsToShortcuts() throws {
    let model = LibraryModel()
    let machine = Machine(id: "test-active", name: "Arch")
    model.stage([machine], selected: machine.id, guest: machine.id, run: .running)
    model.beginOnboarding()
    #expect(model.practice == nil)
    model.showSettings(.shortcuts)
    model.replayShortcut()
    let session = try #require(model.practice)
    model.finishPractice(session, success: false)
    #expect(model.practice == nil)
    model.replayShortcut()
    let second = try #require(model.practice)
    model.finishPractice(session, success: false)
    #expect(model.practice === second)
    second.state.update(ShortcutPractice.modifiers, key: h)
    second.state.update([])
    model.finishPractice(second, success: true)
    #expect(model.practice == nil)
    #expect(model.pane == .settings && model.settingsTab == .shortcuts)
    #expect(model.run == .running && model.guest == machine.id)
}
