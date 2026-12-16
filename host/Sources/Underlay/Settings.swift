// The settings' pages, which the library shows (Library.swift): a
// machine's own (processors, memory, disk; what the Mac shares with it)
// under that machine, and the app's (displays, what Linux follows the Mac
// in, the keys and permissions, the logs) under Settings.
import AppKit
import Hypervisor
import SwiftUI

/// What the guest was started with, to say when a change waits for a restart.
struct MachineSettings: Equatable {
    var cpus = Bundled.cpus
    var memoryMiB = Bundled.memoryMiB
    var diskBytes = Bundled.diskBytes
    var nested = Machines.current.startNested
    var bridgeInterface = Machines.current.bridgeInterface
    var shares = Machines.current.shares
    var forwardPorts = Config.forwardPorts
    var openOnMac = Config.openOnMac
    var appIDs = MacApps.ids
    /// The displays Linux stays below the notch of.
    var hiddenNotches = Screens.hiddenNotches
}

final class SettingsModel: ObservableObject {
    // Edits are always addressed to this machine, even if a different
    // guest is running or selection changes while a sheet is open.
    private(set) var target: Machine
    private var restoring = false
    static let canNest: Bool = {
        var supported = false
        return hv_vm_config_get_el2_supported(&supported) == HV_SUCCESS && supported
    }()
    @Published var bridges = LAN.available
    @Published var bridgeInterface: String? { didSet { edit { $0.bridgeInterface = bridgeInterface } } }
    @Published var nested: Bool { didSet { edit { $0.nested = nested } } }
    @Published var cpus: Double { didSet { edit { $0.cpus = Int(cpus) } } }
    @Published var memoryGB: Double { didSet { edit { $0.memoryMiB = Int(memoryGB) * 1024 } } }
    @Published var diskGB: Int { didSet { edit { $0.diskGiB = diskGB } } }
    var liveShares: LiveShares?
    @Published var shares: [SharedFolder] {
        didSet {
            guard !restoring else { return }
            edit { $0.shares = shares }
            if target.shares == shares { liveShares?.update(shares) }
        }
    }
    @Published var diskUsed: UInt64
    /// What the running guest has; nil when none runs.
    @Published var booted: MachineSettings?
    /// The displays connected now; whose each is, is kept by Screens.
    @Published var displays: [ConnectedDisplay]
    /// The machine has displays of its own.
    @Published var ownDisplays: Bool
    var onDisplays: () -> Void = {}

    func give(_ display: String, to owner: Owner) {
        guard ownDisplays else { return }
        edit { $0.displays?[display] = owner.rawValue }
        changedDisplays()
    }

    /// The machine takes displays of its own, starting from how they are
    /// now, or goes back to the app's.
    func setOwnDisplays(_ on: Bool) {
        guard on != ownDisplays else { return }
        edit { m in
            m.displays = on ? Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0.owner.rawValue) }) : nil
        }
        ownDisplays = target.displays != nil
        changedDisplays()
    }

    private func changedDisplays() {
        displays = Screens.connected(machine: target)
        onDisplays()
    }

    /// The notch choice belongs to the display, not the machine.
    func hideNotch(_ display: String, _ on: Bool) {
        Screens.setHideNotch(on, of: display)
        displays = Screens.connected(machine: target)
    }

    /// A cable in or out while the page shows.
    func refreshDisplays() {
        let now = Screens.connected(machine: booted != nil && target.id == Machines.current.id ? Machines.current : target)
        if !ConnectedDisplay.same(now, displays) { displays = now }
    }

    let minDiskGB: Int
    let maxCPUs = ProcessInfo.processInfo.activeProcessorCount
    let maxMemoryGB = Int(ProcessInfo.processInfo.physicalMemory >> 30)

    var onRestart: () -> Void = {}

    private func edit(_ change: (inout Machine) -> Void) {
        guard !restoring else { return }
        do {
            target = try Machines.edit(target.id, change)
        } catch {
            restoring = true
            cpus = Double(target.effectiveCPUs)
            memoryGB = Double(max(1, target.effectiveMemoryMiB / 1024))
            diskGB = max(target.effectiveDiskGB, minDiskGB)
            bridgeInterface = target.bridgeInterface
            nested = target.startNested
            shares = target.shares
            restoring = false
            DispatchQueue.main.async { Ask.failed("Couldn’t save machine settings", error) }
        }
    }

    init(target: Machine = Machines.current) {
        self.target = target
        ownDisplays = target.displays != nil
        displays = Screens.connected(machine: target)
        diskUsed = target.diskUsedBytes
        cpus = Double(target.effectiveCPUs)
        memoryGB = Double(max(1, target.effectiveMemoryMiB / 1024))
        let disk = target.effectiveDiskGB
        let size = (try? FileManager.default.attributesOfItem(atPath: target.disk.path)[.size] as? NSNumber)?.intValue ?? 0
        // The disk only grows: never offer less than it is.
        minDiskGB = max(16, (size + (1 << 30) - 1) >> 30)
        diskGB = max(disk, minDiskGB)
        bridgeInterface = target.bridgeInterface
        nested = target.startNested
        shares = target.shares
    }

    var machine: MachineSettings {
        MachineSettings(cpus: Int(cpus), memoryMiB: Int(memoryGB) * 1024, diskBytes: UInt64(diskGB) << 30,
                        nested: nested, bridgeInterface: bridgeInterface, shares: shares, forwardPorts: Config.forwardPorts,
                        openOnMac: Config.openOnMac, appIDs: MacApps.ids)
    }

    var pendingSections: [String] {
        guard let running = booted else { return [] }
        let next = machine
        var sections = [String]()
        if running.cpus != next.cpus || running.memoryMiB != next.memoryMiB || running.diskBytes != next.diskBytes
            || running.nested != next.nested || running.bridgeInterface != next.bridgeInterface {
            sections.append(LibraryModel.Tab.resources.title)
        }
        if running.shares != next.shares, liveShares?.pending == nil {
            sections.append(LibraryModel.Tab.sharing.title)
        }
        if running.forwardPorts != next.forwardPorts || running.openOnMac != next.openOnMac || running.appIDs != next.appIDs {
            sections.append(LibraryModel.SettingsTab.integrations.title)
        }
        if running.hiddenNotches != next.hiddenNotches {
            sections.append(LibraryModel.Tab.displays.title)
        }
        return sections
    }

    var needsRestart: Bool { !pendingSections.isEmpty }

    /// Once a second while the window shows. Only what changed is set:
    /// setting a published value redraws the window whether or not it
    /// differs.
    func refresh() {
        refreshDisplays()
        let currentBridges = LAN.available
        if bridges != currentBridges { bridges = currentBridges }
        let used = target.diskUsedBytes
        if used != diskUsed { diskUsed = used }
    }

    func addFolder(in window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Share"
        panel.message = "Choose folders for Linux to see under /mnt/mac."
        let add = { [weak self] (r: NSApplication.ModalResponse) in
            guard r == .OK, let self else { return }
            self.shares = SharedFolder.adding(panel.urls, to: self.shares)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: add) } else { add(panel.runModal()) }
    }
}

struct RestartNote: View {
    @ObservedObject var preferences: AppPreferences
    @ObservedObject var model: SettingsModel
    let machineName: String

    var body: some View {
        let sections = model.pendingSections
        if !sections.isEmpty {
            Card {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.clockwise").foregroundStyle(Theme.accent)
                    Text("Restart \(machineName) to apply changes in \(sections.formatted(.list(type: .and))).")
                        .font(.system(size: 13)).lineLimit(2)
                    Spacer()
                    Button("Restart…") {
                        if Ask.text("Restart \(machineName)?", "Save your work in \(machineName) first.", button: "Restart") != nil {
                            model.onRestart()
                        }
                    }.ubutton(.secondary, .small)
                }.padding(12)
            }
        }
    }
}

struct MachineTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        SettingsPage {
            SettingsGroup("Hardware") {
                LabeledContent {
                    Slider(value: $model.cpus, in: 1...Double(model.maxCPUs), step: 1).frame(width: 190)
                    Text("\(Int(model.cpus))").monospacedDigit().frame(width: 44, alignment: .trailing)
                } label: {
                    Text("Processors")
                }
                LabeledContent {
                    Slider(value: $model.memoryGB, in: 2...Double(max(4, model.maxMemoryGB - 2)), step: 1).frame(width: 190)
                    Text("\(Int(model.memoryGB)) GB").monospacedDigit().frame(width: 44, alignment: .trailing)
                } label: {
                    Text("Memory")
                    Text("\(model.maxMemoryGB) GB installed on this Mac")
                }
                LabeledContent {
                    Stepper("\(model.diskGB) GB", value: $model.diskGB, in: model.minDiskGB...4096, step: 16)
                } label: {
                    Text("Disk capacity")
                    Text("\(Config.gigabytes(model.diskUsed)) used on this Mac")
                }
                if SettingsModel.canNest || model.nested {
                    Toggle(isOn: $model.nested) {
                        Text("Nested virtualization")
                        Text(SettingsModel.canNest
                             ? "Run virtual machines with KVM in Linux. This may reduce performance."
                             : "Turn this off to start Linux on this Mac.")
                    }
                }
            }
            SettingsGroup("Network") {
                if !model.bridges.isEmpty || model.bridgeInterface != nil {
                    Picker("Connection", selection: $model.bridgeInterface) {
                        Text("Shared with macOS").tag(nil as String?)
                        ForEach(model.bridges.keys.sorted(), id: \.self) { nic in
                            Text("Bridged via \(nic)").tag(Optional(nic))
                        }
                        if let nic = model.bridgeInterface, model.bridges[nic] == nil {
                            Text("\(nic) unavailable").tag(Optional(nic))
                        }
                    }
                    if let nic = model.bridgeInterface {
                        Text(model.bridges[nic] == nil
                             ? "Start the bridge or use the shared network."
                             : "Linux is visible on the local network. Port forwarding is off.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    LabeledContent("Connection", value: "Shared with macOS")
                }
            }
            if let volume = model.target.encryptedVolume {
                DiskAccess(volume: volume).id(volume)
            } else if model.target.desktop != nil {
                SettingsGroup("Disk encryption") {
                    LabeledContent("Encryption", value: "Off")
                }
            }
        }
    }
}

private struct DiskAccess: View {
    let volume: String
    @State private var saved = false
    @State private var confirming = false

    var body: some View {
        SettingsGroup("Disk encryption") {
            LabeledContent("LUKS2") {
                HStack {
                    Text(saved ? "Touch ID or passphrase" : "Passphrase")
                        .foregroundStyle(.secondary)
                    if saved {
                        Button("Forget Saved Key…") { confirming = true }
                            .confirmationDialog("Forget the key for this disk and its copies?", isPresented: $confirming) {
                                Button("Forget Key", role: .destructive) {
                                    do {
                                        try DiskLock.forget(volume)
                                        saved = false
                                    } catch {
                                        Ask.failed("Couldn’t remove the saved disk key", error)
                                    }
                                }
                            } message: {
                                Text("The disk passphrase will be required at startup.")
                            }
                    }
                }
            }
        }
        .onAppear { saved = DiskLock.hasKey(volume) }
    }
}

struct SharingTab: View {
    @ObservedObject var preferences: AppPreferences
    let openPermissions: () -> Void
    @StateObject private var mounts = ShareMounts()
    @ObservedObject var model: SettingsModel

    @ViewBuilder private func changeStatus(_ folder: SharedFolder) -> some View {
        if let live = model.liveShares, let message = live.messages[folder.name] {
            HStack {
                Text(message).font(.callout).foregroundStyle(.secondary)
                if live.canRetry(folder.name) {
                    Button("Retry") { live.retry(folder.name) }
                        .buttonStyle(.borderless).accessibilityLabel("Retry sharing change for \(folder.name)")
                }
            }
        }
    }

    private func folderRow(_ folder: Binding<SharedFolder>) -> some View {
        let share = folder.wrappedValue
        return HStack {
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: share.path)])
            } label: { Image(systemName: "folder").foregroundStyle(Theme.accent) }
            .buttonStyle(.plain).help("Show in Finder")
            VStack(alignment: .leading) {
                Text((share.path as NSString).abbreviatingWithTildeInPath)
                    .lineLimit(1).truncationMode(.middle).help(share.path)
                Text("/mnt/mac/\(share.name)").font(.callout.monospaced()).foregroundStyle(.secondary)
                if let text = mounts.description(share, booted: model.booted?.shares),
                   model.liveShares?.messages[share.name] == nil || model.booted?.shares.contains(where: { $0.path == share.path }) == true {
                    Text(text).font(.callout).foregroundStyle(.secondary)
                }
                changeStatus(share)
            }
            Spacer()
            Picker("Access to \(share.name)", selection: folder.readOnly) {
                Text("Read and write").tag(false)
                Text("Read only").tag(true)
            }
            .labelsHidden().frame(width: 140)
            Button {
                let path = share.path
                model.shares.removeAll { $0.path == path }
            } label: { Image(systemName: "minus.circle") }
            .buttonStyle(.borderless).help("Stop sharing this folder")
            .accessibilityLabel("Stop sharing \(share.name)")
        }
    }

    // Removed folders stay visible until Linux confirms the change.
    private var removedFolders: [SharedFolder] {
        let booted = model.booted?.shares ?? []
        let unconfirmed = model.liveShares?.unconfirmed ?? []
        return (booted + unconfirmed).filter { old in
            !model.shares.contains { $0.path == old.path && $0.name == old.name }
        }
    }

    var body: some View {
        SettingsPage {
            SettingsGroup("Camera and microphone", link: "Permissions", action: openPermissions) {
                CameraControl(machine: model.target, allowed: preferences.access.camera == .authorized)
                LabeledContent("Microphone", value: preferences.access.microphone == .authorized
                    ? "Allowed for all machines" : "No access")
            }
            SettingsGroup("Shared folders", note: model.shares.isEmpty ? nil :
                "Close open files in Linux before changing access.") {
                ForEach($model.shares) { folderRow($0) }
                ForEach(removedFolders) { old in
                    VStack(alignment: .leading) {
                        Text((old.path as NSString).abbreviatingWithTildeInPath)
                        if model.booted?.shares.contains(old) == true {
                            Text(old.readOnly ? "Linux still has read access." : "Linux still has read and write access.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        changeStatus(old)
                    }
                }
                HStack {
                    if model.shares.isEmpty {
                        Text("No shared folders").foregroundStyle(Theme.text2)
                        Spacer()
                    }
                    Button("Add Folder…") { model.addFolder(in: NSApp.keyWindow) }
                    if mounts.retrying {
                        ProgressView().controlSize(.small)
                        Text("Mounting…")
                    } else if model.shares == model.booted?.shares, mounts.states.values.contains(.missing) {
                        Button("Retry Missing Mounts") { mounts.request(retry: true) }
                    }
                }
            }
            USBSection(socket: model.booted != nil && model.target.id == Machines.current.id ? Bundled.usbSocket : nil)
        }
        .task(id: [model.target.id] + (model.booted?.shares.map(\.name) ?? [])) {
            await mounts.observe(model.booted?.shares ?? [])
        }
    }
}

struct DisplaysTab: View {
    @ObservedObject var model: SettingsModel
    let openDefaults: () -> Void

    var body: some View {
        SettingsPage {
            SettingsGroup("Layout", link: model.ownDisplays ? nil : "Edit Display Defaults", action: openDefaults) {
                Toggle(isOn: Binding(get: { !model.ownDisplays }, set: { model.setOwnDisplays(!$0) })) {
                    Text("Use display defaults")
                    Text(model.ownDisplays ? "Only new displays follow the defaults." : "Turn this off to customize the layout for this machine.")
                }
            }
            DisplayAssignment(displays: model.displays, following: !model.ownDisplays,
                              give: model.give, hideNotch: model.hideNotch)
        }
    }
}

struct DefaultDisplaysTab: View {
    @ObservedObject var model: AppPreferences

    var body: some View {
        SettingsPage {
            DisplayAssignment(displays: model.defaultDisplays, following: false,
                              give: model.give, hideNotch: model.hideNotch)
            SettingsGroup("New displays") {
                Picker("Assign new displays to", selection: $model.newDisplayOwner) {
                    Text("Linux").tag(Owner.linux)
                    Text("macOS").tag(Owner.mac)
                }
                if model.defaultDisplays.count > 1 { LabeledContent(GuestShortcut.display.title) { GuestShortcut.display.keys } }
            }
        }
    }
}

private struct DisplayAssignment: View {
    let displays: [ConnectedDisplay]
    let following: Bool
    let give: (String, Owner) -> Void
    let hideNotch: (String, Bool) -> Void

    private func arrangement(in size: CGSize) -> some View {
        let frames = displays.map(\.screen.frame)
        let all = frames.reduce(frames.first ?? .zero) { $0.union($1) }
        let k = all.width > 0 && all.height > 0
            ? min((size.width - 24) / all.width, (size.height - 24) / all.height) : 1
        let ox = (size.width - all.width * k) / 2, oy = (size.height - all.height * k) / 2
        return ZStack(alignment: .topLeading) {
            ForEach(displays) { d in
                let f = d.screen.frame
                let linux = d.owner == .linux
                Button {
                    give(d.id, d.owner.other)
                } label: {
                    VStack(spacing: 2) {
                        Text(d.name).font(.system(size: 11, weight: .medium)).lineLimit(1)
                        Text(linux ? "Linux" : "macOS").font(.system(size: 10))
                    }
                    .padding(.horizontal, 4)
                    .frame(width: max(f.width * k - 4, 1), height: max(f.height * k - 4, 1))
                    .foregroundStyle(linux ? Brand.accent : Color.secondary)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(linux ? Brand.accent.opacity(0.16) : Color.primary.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(linux ? Brand.accent : Color.primary.opacity(0.3), lineWidth: 1.5))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!choice || following)
                .accessibilityLabel("\(d.name), \(linux ? "Linux" : "macOS")")
                .accessibilityHint("Gives the display to the other system")
                // AppKit's y grows upwards from the main screen's bottom.
                .offset(x: ox + (f.minX - all.minX) * k + 2, y: oy + (all.maxY - f.maxY) * k + 2)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    private func owner(_ d: ConnectedDisplay) -> Binding<Owner> {
        Binding(get: { d.owner }, set: { give(d.id, $0) })
    }

    /// With one display, switching systems takes over the same screen.
    private var choice: Bool { displays.count > 1 }

    var body: some View {
        SettingsGroup("Connected displays", note: choice
            ? "Arrange displays in macOS System Settings."
            : "Connect another display to use Linux and macOS side by side.") {
            GeometryReader { g in arrangement(in: g.size) }
                .frame(height: 170)

            // Each display's own row, then its notch choice. A lone notched
            // panel has the choice too, without the owner row.
            ForEach(displays) { d in
                if choice {
                    LabeledContent {
                        Picker("System", selection: owner(d)) {
                            Text("Linux").tag(Owner.linux)
                            Text("macOS").tag(Owner.mac)
                        }
                        .labelsHidden().pickerStyle(.segmented).frame(width: 174)
                        .disabled(following)
                    } label: {
                        Text(d.name)
                        let m = Screens.mode(d.screen)
                        Text(verbatim: "\(m.width) × \(m.height)")
                    }
                }
                if Screens.notchInset(d.screen) > 0 {
                    Toggle(isOn: Binding(get: { d.hideNotch }, set: { hideNotch(d.id, $0) })) {
                        Text("Hide the notch on \(d.name)")
                        let m = Screens.mode(d.screen, hideNotch: true)
                        Text(verbatim: "Keep Linux below the camera notch in full screen, at \(m.width) × \(m.height). Applies the next time Linux starts.")
                    }
                }
            }
        }
    }
}
