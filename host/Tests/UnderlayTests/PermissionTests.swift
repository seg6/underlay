import AVFoundation
import Foundation
import Testing
@testable import Underlay

private let allowed = RequiredAccess(keys: true, microphone: .authorized, camera: .authorized)

@Test @MainActor func creationDoesNotRequireAccessGrants() {
    let model = LibraryModel()
    model.stage([], selected: nil)
    var cases = [RequiredAccess(keys: false, microphone: .authorized, camera: .authorized)]
    for status in [AVAuthorizationStatus.notDetermined, .denied, .restricted] {
        cases.append(RequiredAccess(keys: true, microphone: status, camera: .authorized))
        cases.append(RequiredAccess(keys: true, microphone: .authorized, camera: status))
    }
    for missing in cases {
        model.readAccess = { missing }
        model.new(.debian)
        #expect(model.asking)
        #expect(model.missingAccess == missing)
        model.cancelNew()
        let image = URL(fileURLWithPath: "/tmp/example.img")
        model.new(image: image)
        #expect(model.draft.image == image)
        model.cancelNew()
    }
    model.readAccess = { allowed }
    model.new(.debian)
    #expect(model.missingAccess == nil && model.asking)
}

@Test @MainActor func revocationAlertsWithoutLosingTheDraft() {
    let model = LibraryModel()
    model.stage([], selected: nil)
    model.readAccess = { allowed }
    model.new(.fedora)
    model.draft.name = "alice"
    model.readAccess = { RequiredAccess(keys: true, microphone: .denied, camera: .authorized) }
    model.refreshAccess()
    #expect(model.missingAccess?.microphone == .denied)
    #expect(model.asking && model.draft.name == "alice" && model.draft.distro == .fedora)
    model.readAccess = { allowed }
    model.refreshAccess()
    #expect(model.missingAccess == nil && model.asking)
    #expect(model.draft.name == "alice" && model.draft.distro == .fedora)
}

@Test @MainActor func missingAccessDoesNotRedirectOrPowerOffTheGuest() {
    let model = LibraryModel()
    let machine = Machine(id: "test-active", name: "Arch")
    model.stage([machine], selected: machine.id, guest: machine.id, run: .running)
    model.readAccess = { RequiredAccess(keys: false, microphone: .authorized, camera: .authorized) }
    model.onReopen = { _, _ in Issue.record("Reopening would shut down the guest") }
    model.new()
    #expect(model.provisioning == .distribution && model.run == .running)
    model.cancelNew()
    model.showMachine(.resources)
    #expect(model.pane == .machine && model.editor?.target.id == machine.id)
}

@Test @MainActor func browsingDistributionsDoesNotStopTheActiveMachine() {
    let model = LibraryModel()
    let machine = Machine(id: "test-active", name: "Arch")
    model.stage([machine], selected: machine.id, guest: machine.id, run: .running)
    model.onReopen = { _, _ in Issue.record("Unexpected shutdown") }
    model.new()
    #expect(model.provisioning == .distribution)
    model.cancelNew()
    #expect(!model.asking && model.run == .running && model.selected == machine.id)
}

@Test @MainActor func newMachineKeepsTheChosenSourceAcrossRelaunch() {
    let model = LibraryModel()
    let machine = Machine(id: "test-stopped", name: "Arch")
    model.stage([machine], selected: machine.id, guest: machine.id, run: .off)
    var arguments: [String] = []
    model.onReopen = { _, args in arguments = args }
    model.new(.debian)
    #expect(arguments == ["--new-distro", "debian"])
    let image = URL(fileURLWithPath: "/tmp/example disk.img")
    model.new(image: image)
    #expect(arguments == ["--new-image", image.path])
    model.stage([machine], selected: machine.id)
    model.new(image: image)
    #expect(model.provisioning == .configuration && model.draft.image == image)
    model.cancelNew()
    #expect(model.draft.image == nil)
}

@Test @MainActor func newFromEmptySettingsOpensPickerWithoutAccess() {
    let model = LibraryModel()
    model.stage([], selected: nil)
    model.showSettings(.general)
    model.readAccess = { RequiredAccess(keys: true, microphone: .denied, camera: .authorized) }
    model.new()
    #expect(model.provisioning == .distribution && model.settingsTab == .general)
    model.cancelNew()
    model.readAccess = { allowed }
    model.new()
    #expect(model.provisioning == .distribution)
}

@Test @MainActor func linuxTouchIDFollowsEnrollmentUntilExplicitlyChanged() throws {
    let suite = "underlay-touch-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let touch = Touch(defaults: defaults, enrolled: false)
    #expect(!touch.enabled)
    touch.refreshEnrollment(true)
    #expect(touch.enabled)
    #expect(defaults.object(forKey: "touchID") == nil)
    #expect(Touch(defaults: defaults, enrolled: true).enabled)

    touch.enabled = false
    touch.refreshEnrollment(false)
    touch.refreshEnrollment(true)
    #expect(!touch.enabled)
    #expect(!Touch(defaults: defaults, enrolled: true).enabled)
    touch.enabled = true
    #expect(Touch(defaults: defaults, enrolled: true).enabled)
}

@Test func macMediaControlsDefaultOnAndRespectAnExplicitChoice() throws {
    let suite = "underlay-media-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    #expect(Media.isEnabled(in: defaults))
    #expect(defaults.object(forKey: "mediaInLinux") == nil)
    defaults.set(false, forKey: "mediaInLinux")
    #expect(!Media.isEnabled(in: defaults))
    defaults.set(true, forKey: "mediaInLinux")
    #expect(Media.isEnabled(in: defaults))
}
