import Foundation
import Testing
@testable import Underlay

@Test func settingsPersistOnlyToTargetMachine() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = dir.appendingPathComponent("a.json")
    let b = dir.appendingPathComponent("b.json")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(Machine(id: "a", name: "Arch")).write(to: a)
    try encoder.encode(Machine(id: "b", name: "Debian")).write(to: b)
    let original = try Data(contentsOf: a)
    let folder = SharedFolder(path: "/Projects", name: "Projects", readOnly: true)
    _ = try Machines.editFile(b, id: "b") { $0.shares = [folder] }
    _ = try Machines.editFile(b, id: "b") { $0.name = "Work" }
    let after = try Machines.editFile(b, id: "b") {
        $0.memoryMiB = 8192
        $0.cpus = 4
        $0.diskGiB = 64
    }
    #expect(after.shares == [folder])
    #expect(after.name == "Work")
    #expect(after.effectiveMemoryMiB == 8192)
    #expect(after.effectiveCPUs == 4)
    #expect(after.effectiveDiskGB == 64)
    #expect(try Data(contentsOf: a) == original)
    try FileManager.default.removeItem(at: b)
    #expect(throws: Error.self) { try Machines.editFile(b, id: "b") { $0.shares = [] } }
    #expect(!FileManager.default.fileExists(atPath: b.path))
}

@Test func addingSharesKeepsPermissionsAndUniqueMountPoints() {
    let first = SharedFolder(path: "/one/Data", name: "Data", readOnly: true)
    let urls = ["/one/./Data", "/two/Data", "/two/Data"].map { URL(fileURLWithPath: $0) }
    let result = SharedFolder.adding(urls, to: [first])
    #expect(result == [first, SharedFolder(path: "/two/Data", name: "Data-2", readOnly: false)])
}

@MainActor @Test func resourceAndFolderChangesRequireRestartOnlyWhenRunning() {
    let model = SettingsModel()
    #expect(!model.needsRestart)
    var started = model.machine
    model.booted = started
    #expect(!model.needsRestart)
    started.memoryMiB += 1024
    model.booted = started
    #expect(model.needsRestart)
    started.memoryMiB -= 1024
    started.shares.append(SharedFolder(path: "/Projects", name: "Projects", readOnly: false))
    model.booted = started
    #expect(model.needsRestart)
    model.booted = nil
    #expect(!model.needsRestart)
}

@MainActor @Test func inspectingAnotherMachineKeepsRunningEditor() {
    let model = LibraryModel()
    let running = Machine(id: "test-active", name: "Arch")
    var other = Machine(id: "test-inactive", name: "Debian")
    other.cpus = 3
    other.shares = [SharedFolder(path: "/Projects", name: "Projects", readOnly: true)]
    model.stage([running, other], selected: running.id, guest: running.id, run: .running)
    let active = model.settings
    let appPreferences = model.preferences
    model.staged = false
    model.select(other.id)
    #expect(model.editable)
    #expect(model.editor?.target.id == other.id)
    #expect(model.editor?.shares == other.shares)
    #expect(model.editor?.cpus == 3)
    #expect(model.editor?.booted == nil)
    #expect(model.settings === active)
    #expect(model.preferences === appPreferences)
    #expect(model.guest == running.id)
    model.select(running.id)
    #expect(model.editor === active)
}

@MainActor @Test func nestedIsPerMachineAndAppliesAtBoot() {
    var machine = Machine(id: "nested-machine", name: "Lab")
    machine.nested = true
    machine.kernelArguments = "root=/dev/vda rootfstype=ext4 rootwait"
    #expect(machine.startNested)
    let model = SettingsModel(target: machine)
    #expect(model.nested)
    model.booted = model.machine
    #expect(!model.needsRestart)
    model.booted?.nested = false
    #expect(model.needsRestart)
}

@Test func everyBaseRequiresBootMetadata() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    for distro in Distro.allCases {
        #expect(ImageBuild.base(distro).lastPathComponent == "base-\(distro.rawValue).img")
        let name = "distro=\(distro.rawValue)\nname=\(distro.title)\n"
        try (name + "arguments=rootfstype=ext4\n").write(to: path, atomically: true, encoding: .utf8)
        #expect(ImageBuild.Found(path) == nil)
        let args = "root=/dev/vda rootfstype=ext4 rootwait"
        try (name + "arguments=\(args)\n").write(to: path, atomically: true, encoding: .utf8)
        let metadata = try #require(ImageBuild.Found(path))
        try metadata.write(to: path)
        #expect(ImageBuild.Found(path)?.arguments == args)
    }
}

@MainActor @Test func settingsReturnToTheSelectedMachineAndGuestActionsTargetTheGuest() {
    let model = LibraryModel()
    let active = Machine(id: "test-active", name: "Arch")
    let other = Machine(id: "test-inactive", name: "Debian")
    model.stage([active, other], selected: active.id, guest: active.id, run: .running)
    model.staged = false
    model.select(other.id)
    model.tab = .displays
    model.showSettings(.displays)
    #expect(model.pane == .settings)
    #expect(model.settingsTab == .displays)
    #expect(model.selected == other.id)
    #expect(model.settings?.target.id == active.id)
    model.showMachine()
    #expect(model.editor?.target.id == other.id)
    #expect(model.tab == .displays)
    model.showSettings(.permissions)
    model.showMachine(.sharing)
    #expect(model.editor?.target.id == other.id)
    #expect(model.tab == .sharing)
    model.showMachine(.resources, fromGuest: true)
    #expect(model.editor?.target.id == active.id)
    #expect(model.tab == .resources)
}

@MainActor @Test func settingsBeforeSetupDoNotSelectAMachineOrDiscardTheDraft() {
    let model = LibraryModel()
    model.stage([], selected: nil)
    model.showSettings()
    #expect(model.pane == .settings)
    #expect(model.settings == nil)
    #expect(model.current == nil && model.selected == nil && !model.editable)
    model.showMachine()
    model.new(.debian)
    model.draft.name = "alice"
    model.showSettings()
    #expect(model.pane == .machine && model.asking && model.draft.name == "alice")
}

@MainActor @Test func restartNoteIdentifiesChangedSections() {
    let model = SettingsModel(target: Machine(id: "test-sections", name: "Debian"))
    model.booted = model.machine
    model.booted?.cpus += 1
    model.booted?.memoryMiB += 1024
    model.booted?.openOnMac.toggle()
    #expect(model.pendingSections == ["Resources", "Integrations"])
    model.booted?.shares.append(SharedFolder(path: "/tmp/example", name: "example", readOnly: true))
    #expect(model.pendingSections == ["Resources", "Sharing", "Integrations"])
    model.booted?.hiddenNotches.insert("display-a")
    #expect(model.pendingSections == ["Resources", "Sharing", "Integrations", "Displays"])
    model.booted = model.machine
    #expect(model.pendingSections.isEmpty)
}

@MainActor @Test func settingsMenuClosesWithoutLosingTheInspectedMachine() {
    let model = LibraryModel()
    let machine = Machine(id: "test-inspected", name: "Debian")
    model.stage([machine], selected: machine.id)
    model.showMachine(.sharing)
    for section in LibraryModel.SettingsTab.allCases {
        model.settingsMenuOpen = true
        model.showSettings(section)
        #expect(!model.settingsMenuOpen && model.settingsTab == section)
        model.showMachine()
        #expect(model.selected == machine.id && model.tab == .sharing)
    }
    model.settingsMenuOpen = true
    #expect(model.canOpenPicker)
    model.new()
    #expect(!model.settingsMenuOpen && !model.canOpenPicker)
    model.new(.debian)
    model.draft.name = "alice"
    model.new()
    #expect(model.provisioning == .configuration && model.draft.name == "alice")
    model.cancelNew()
    #expect(model.canOpenPicker)
}
