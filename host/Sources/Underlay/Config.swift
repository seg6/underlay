// The app's settings, in its defaults (`defaults read <bundle id>`): what
// the settings window shows and the rest of the app reads. A setting of the
// machine itself (processors, memory, disk, shared folders) is kept with
// the machine (Machines.swift) and read when the guest starts, so a change
// waits for the next start.
import AppKit
import ServiceManagement

/// A folder of the Mac's the guest sees, at /mnt/mac/NAME.
struct SharedFolder: Codable, Equatable, Identifiable {
    var path: String
    var name: String
    var readOnly: Bool

    var id: String { path }
    /// The virtio-fs tag the guest's mount-shares looks for.
    var tag: String { "mac-" + name }

    /// Keep a folder's mount point and permissions when it is picked again.
    static func adding(_ urls: [URL], to existing: [SharedFolder]) -> [SharedFolder] {
        var result = existing
        for url in urls {
            let path = url.standardizedFileURL.path
            guard !result.contains(where: { $0.path == path }) else { continue }
            result.append(SharedFolder(path: path, name: name(for: path, taken: result.map(\.name)), readOnly: false))
        }
        return result
    }

    /// A name for the guest's mount point from the folder's own: what a
    /// path takes without quoting, short enough for a virtio-fs tag (36
    /// bytes with the prefix), and not one of `taken`.
    static func name(for path: String, taken: [String]) -> String {
        let last = (path as NSString).lastPathComponent
        var base = String(last.unicodeScalars.map { s -> Character in
            let ok = ("a"..."z").contains(s) || ("A"..."Z").contains(s) || ("0"..."9").contains(s) || s == "-" || s == "_"
            return ok ? Character(s) : "-"
        }.prefix(28))
        base = base.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if base.isEmpty { base = "folder" }
        var name = base
        var n = 2
        while taken.contains(name) {
            name = "\(base)-\(n)"
            n += 1
        }
        return name
    }
}

enum Config {
    private static var d: UserDefaults { .standard }

    private static func flag(_ key: String, default value: Bool) -> Bool {
        d.object(forKey: key) as? Bool ?? value
    }

    /// underlayd's arguments for the shared folders that still exist.
    static var shareArguments: [String] {
        Machines.current.shares.flatMap { s -> [String] in
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: s.path, isDirectory: &isDir), isDir.boolValue else {
                NSLog("Underlay: shared folder %@ is gone; not shared", s.path)
                return []
            }
            return [s.readOnly ? "--share-ro" : "--share", "\(s.tag)=\(s.path)"]
        }
    }

    /// underlayd's arguments for the attached disk images that still
    /// exist. One that is gone is left out, as a folder is: Linux starts
    /// without it.
    static var diskArguments: [String] {
        Machines.current.attachedDisks.prefix(AttachedDisk.limit).flatMap { d -> [String] in
            guard d.exists else {
                NSLog("Underlay: disk image %@ is gone; not attached", d.path)
                return []
            }
            return d.argument
        }
    }

    /// What the Mac copies goes to the guest, and the other way. The older
    /// "clipboard" switch turns both off.
    static var clipboardToLinux: Bool {
        get { flag("clipboard", default: true) && flag("clipboardToLinux", default: true) }
        set { d.set(newValue, forKey: "clipboardToLinux") }
    }

    static var clipboardToMac: Bool {
        get { flag("clipboard", default: true) && flag("clipboardToMac", default: true) }
        set { d.set(newValue, forKey: "clipboardToMac") }
    }

    /// The Mac's localhost reaches what listens in Linux (underlayd,
    /// forward.rs). On unless switched off; read at each start.
    static var forwardPorts: Bool {
        get { flag("forwardPorts", default: true) }
        set { d.set(newValue, forKey: "forwardPorts") }
    }

    /// Linux may have the Mac open a web address or show a shared file in
    /// the Finder (`mac-open` there; underlayd, hostopen.rs). Likewise.
    static var openOnMac: Bool {
        get { flag("openOnMac", default: true) }
        set { d.set(newValue, forKey: "openOnMac") }
    }

    /// Opening the app at login, which macOS keeps (System Settings,
    /// General, Login Items). Off unless switched on.
    static var startAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("Underlay: login item: %@", error.localizedDescription)
            }
        }
    }

    /// The disk's size on the Mac: the blocks it has, not its length.
    static var diskUsedBytes: UInt64 {
        Machines.current.diskUsedBytes
    }

    static func gigabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f GB", Double(bytes) / Double(1 << 30))
    }
}

/// macOS privacy grants apply across all machines.
enum Permissions {
    static var keys: Bool { AXIsProcessTrusted() }

    /// Only the explicit Allow action may ask for Accessibility. Never
    /// reset a user's existing grants when a build signature changes.
    static func askKeys() {
        guard !keys else { return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    enum Privacy: String, CaseIterable { case accessibility = "Accessibility", microphone = "Microphone", camera = "Camera" }

    static func openPrivacySettings(_ permission: Privacy) {
        let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_\(permission.rawValue)"
        if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
    }
}
