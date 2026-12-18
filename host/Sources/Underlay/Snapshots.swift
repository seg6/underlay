// Pictures of the app's own windows, for looking at the interface without
// clicking through it:
//
//   Underlay --ui-snapshots DIR
//
// Renders the app's own views offscreen using staged machines. No guest
// runs. A test can supply a Linux frame for the running overview.
import AppKit
import SwiftUI

enum Snapshots {
    private static var keep: [AnyObject] = []

    static func run(to dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSApp.setActivationPolicy(.accessory)
        let library = LibraryWindow()
        let model = library.model
        let env = ProcessInfo.processInfo.environment
        library.window.appearance = NSAppearance(named: env["UNDERLAY_PREVIEW_APPEARANCE"] == "light" ? .aqua : .darkAqua)
        let frame = env["UNDERLAY_PREVIEW_FRAME"].flatMap { NSImage(contentsOfFile: $0) }
        let backdrop = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 760, height: 260),
                                styleMask: [.borderless], backing: .buffered, defer: false)
        backdrop.backgroundColor = .darkGray
        keep = [library, backdrop]

        var fedora = Machine(id: "fedora", name: "Fedora")
        fedora.distro = "fedora"; fedora.system = "Fedora Linux 45"; fedora.desktop = env["UNDERLAY_PREVIEW_FRAME"] == nil ? "gnome" : "plasma"
        fedora.shares = [SharedFolder(path: NSHomeDirectory() + "/Projects", name: "Projects", readOnly: false)]
        var arch = Machine(id: "arch", name: "Arch")
        arch.desktop = "hyprland"
        var work = Machine(id: "work", name: "Work")
        work.distro = "ubuntu"; work.system = "Ubuntu 26.04"; work.desktop = "plasma"
        let all = [fedora, arch, work]

        func shot(_ name: String, _ set: @escaping () -> Void) -> (String, () -> Int) {
            (name, {
                library.window.setContentSize(NSSize(width: 1040, height: 680))
                model.previews.removeAll()
                model.tab = .overview
                model.preferences.commandStatus = .available
                model.snapshots = []
                model.stage([], selected: nil)
                model.preferences.setAccess(RequiredAccess(keys: true, microphone: .authorized, camera: .authorized))
                set()
                if model.setup == nil { model.previews["fedora"] = frame }
                library.window.orderBack(nil)
                return library.window.windowNumber
            })
        }
        var steps: [(String, () -> Int)] = [
            shot("access") {
                model.stage([], selected: nil)
                model.readAccess = { RequiredAccess(keys: false, microphone: .notDetermined, camera: .notDetermined) }
                model.refreshAccess()
            },
            shot("access-denied") {
                model.readAccess = { RequiredAccess(keys: true, microphone: .denied, camera: .restricted) }
                model.refreshAccess()
            },
            shot("practice") { model.stagePractice() },
            shot("practice-held") {
                model.stagePractice()
                model.practice?.state.update(ShortcutPractice.modifiers)
            },
            shot("practice-recognized") {
                model.stagePractice()
                model.practice?.state.update(ShortcutPractice.modifiers, key: 4)
            },
            shot("welcome") { model.stage([], selected: nil) },
            shot("empty-settings") { model.showSettings(.general) },
            shot("new") {
                model.stage([], selected: nil)
                model.new(.fedora)
                model.draft.name = "alex"
            },
            shot("new-encrypted") {
                model.stage([], selected: nil)
                model.new(.fedora)
                model.draft.name = "alex"
                model.draft.encrypt = true
            },
            shot("setup-terminal-installed") {
                model.preferences.commandStatus = .installed
                var s = LibraryModel.Setup(machine: "arch", source: "Arch Linux", desktop: .hyprland, imported: false)
                s.progress = 0.31; s.status = "Downloading Arch Linux, 212 of 678 MB"
                model.stage([arch], selected: "arch", setup: s)
            },
            shot("setup-disk") {
                var s = LibraryModel.Setup(machine: "fedora", source: "Fedora 45", desktop: .gnome, imported: false)
                s.progress = 0.31; s.status = "Downloading Fedora 45, 212 of 678 MB"
                model.stage([fedora], selected: "fedora", setup: s)
            },
            shot("setup-error") {
                var s = LibraryModel.Setup(machine: "fedora", source: "Fedora 45", desktop: .gnome, imported: false)
                s.phase = .failed("The download was interrupted. Check your connection and try again.")
                model.stage([fedora], selected: "fedora", setup: s)
            },
            shot("setup-first-boot") {
                var s = LibraryModel.Setup(machine: "fedora", source: "Fedora 45", desktop: .gnome, imported: false)
                s.phase = .firstBoot; s.progress = 1; s.boot = .installing
                model.stage([fedora], selected: "fedora", guest: "fedora", run: .starting, setup: s)
            },
            shot("setup-terminal-small") {
                library.window.setContentSize(NSSize(width: 870, height: 550))
                var s = LibraryModel.Setup(machine: "fedora", source: "Fedora 45", desktop: .gnome, imported: false)
                s.phase = .firstBoot; s.boot = .installing
                model.stage([fedora], selected: "fedora", guest: "fedora", run: .starting, setup: s)
            },
            shot("retry") {
                var s = LibraryModel.Setup(machine: "fedora", source: "Fedora 45", desktop: .gnome, imported: false)
                s.phase = .firstBoot; s.boot = .interrupted
                model.stage([fedora], selected: "fedora", guest: "fedora", run: .running, setup: s)
            },
            shot("ready") {
                model.stage(all, selected: "fedora", guest: "fedora", run: .running)
                model.tab = .overview
            },
            shot("menu") {
                model.stage(all, selected: "fedora", guest: "fedora", run: .running)
                model.settingsMenuOpen = true
            },
            shot("menu-access") {
                model.stage(all, selected: "fedora")
                model.readAccess = { RequiredAccess(keys: true, microphone: .denied, camera: .authorized) }
                model.refreshAccess()
                model.settingsMenuOpen = true
            },
            shot("suspended") {
                model.stage(all, selected: "fedora", guest: "fedora", run: .suspended)
            },
            shot("saved") {
                model.stage(all, selected: "fedora")
                model.tab = .snapshots
                model.snapshots = [DiskSnapshot(url: URL(fileURLWithPath: "/sample.img"),
                                                name: "Before system update", date: Date())]
            },
            shot("pending") {
                model.stage(all, selected: "fedora", guest: "fedora", run: .running)
                model.settings?.booted = model.settings?.machine
                model.settings?.booted?.cpus += 1
                model.settings?.booted?.openOnMac.toggle()
                model.tab = .resources
            },
            shot("disks") {
                // One image that is there and one that has gone.
                let made = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("underlay-snapshot-data.qcow2")
                try? FileManager.default.removeItem(at: made)
                try? DiskImage.createQcow2(at: made, bytes: 64 << 30)
                var disks = fedora
                disks.attachedDisks = [
                    AttachedDisk(path: made.path, name: "data", format: .qcow2, readOnly: false),
                    AttachedDisk(path: "/Volumes/Archive/photos.img", name: "photos", format: .raw, readOnly: true),
                ]
                model.stage([disks, arch, work], selected: "fedora")
                model.tab = .resources
            },
            shot("second") {
                model.stage(all, selected: "fedora", guest: "fedora", run: .running)
                model.new()
            },
            shot("import") {
                model.stage(all, selected: "arch")
                model.new(image: URL(fileURLWithPath: "/Volumes/Linux/system.qcow2"))
            },
            shot("small") {
                library.window.setContentSize(NSSize(width: 870, height: 550))
                var long = fedora
                long.name = "Fedora development workstation"
                model.stage([long, arch, work], selected: "fedora", guest: "fedora", run: .running)
            },
            shot("small-new") {
                library.window.setContentSize(NSSize(width: 870, height: 550))
                model.new(.arch)
                model.draft.name = "alex"
                model.draft.desktop = .hyprland
                model.draft.password = "example"
                model.draft.again = "mismatch"
            },
            shot("off") {
                model.stage(all, selected: "arch")
            },
            shot("other") { model.stage(all, selected: "work", guest: "fedora", run: .running) },
            shot("many") {
                // More machines than the sidebar has room for: it scrolls.
                let many = (1...14).map { i -> Machine in
                    var m = all[i % all.count]
                    m.id = "\(m.id)-\(i)"; m.name = "\(m.name) \(i)"
                    return m
                }
                model.stage(many, selected: many[0].id, guest: many[0].id, run: .running)
            },
        ]
        for tab in [LibraryModel.Tab.sharing, .resources, .displays, .snapshots] {
            steps.append(shot("tab-\(tab.title.lowercased())") {
                if tab == .sharing { model.stage(all, selected: "fedora") }
                else { model.stage(all, selected: "fedora", guest: "fedora", run: .running) }
                model.tab = tab
            })
        }
        for tab in LibraryModel.SettingsTab.allCases {
            let name = tab.title.lowercased().replacingOccurrences(of: " ", with: "-")
            steps.append(shot("settings-\(name)") {
                model.stage(all, selected: "fedora", guest: "fedora", run: .running)
                model.pane = .settings
                model.settingsTab = tab
            })
        }
        steps.append(shot("small-retry") {
            library.window.setContentSize(NSSize(width: 870, height: 550))
            var setup = LibraryModel.Setup(machine: "fedora", source: "Fedora 45", desktop: .gnome, imported: false)
            setup.phase = .firstBoot
            setup.boot = .interrupted
            setup.installLog = "The package download timed out."
            model.stage([fedora], selected: "fedora", guest: "fedora", run: .running, setup: setup)
        })
        steps.append(("toolbar", {
            let view = NSHostingView(rootView: EdgeBarView(machine: fedora, action: { _ in }, mac: {}).padding(.top, 16))
            backdrop.appearance = library.window.appearance
            backdrop.contentView = view
            backdrop.setContentSize(view.fittingSize)
            backdrop.orderBack(nil)
            return backdrop.windowNumber
        }))
        for stopping in [false, true] {
            steps.append((stopping ? "keys-stopping" : "keys", {
                library.window.orderOut(nil)
                backdrop.appearance = library.window.appearance
                backdrop.setContentSize(NSSize(width: stopping ? 460 : 760, height: 260))
                backdrop.orderFront(nil)
                let overlay = EscapeOverlay(over: backdrop, stopping: stopping)
                keep.append(overlay)
                return overlay.windowNumber
            }))
        }

        if let names = env["UNDERLAY_PREVIEW_SCREENS"]?.split(separator: " "), !names.isEmpty {
            steps = steps.filter { names.contains(Substring($0.0)) }
        }

        func take(_ i: Int) {
            guard i < steps.count else { exit(0) }
            let window = steps[i].1()
            // Off every screen: nothing shows while the pictures are taken.
            NSApp.windows.forEach { $0.setFrameOrigin(NSPoint(x: -20000, y: -20000)) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                if let view = NSApp.window(withWindowNumber: window)?.contentView,
                   let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(steps[i].0 + ".png"))
                    take(i + 1)
                    return
                }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                p.arguments = ["-x", "-o", "-l", String(window), dir.appendingPathComponent(steps[i].0 + ".png").path]
                try? p.run()
                p.waitUntilExit()
                take(i + 1)
            }
        }
        take(0)
    }
}
