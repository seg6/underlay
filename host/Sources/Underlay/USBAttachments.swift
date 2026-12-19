// Start the same helper as Sharing, but ask macOS for administrator
// approval without requiring the logged-in user to have sudo access.
import AppKit
import Foundation

final class USBAttachments {
    static let shared = USBAttachments()
    private(set) var busy = false

    struct Boot: Equatable {
        let socket: String
        let pid: pid_t

        static var current: Boot? {
            guard let socket = Bundled.usbSocket?.path, let process = Bundled.usbProcess,
                  process.isRunning, FileManager.default.fileExists(atPath: socket) else { return nil }
            return Boot(socket: socket, pid: process.processIdentifier)
        }
    }

    // Inspect the actual helper, not a sudo/launchctl wrapper. The helper
    // gives up root after capture, so a tick (and a possible detach) only
    // appears once it belongs to this Mac account. No root signal is needed.
    func attached(in boot: Boot) -> [String: Set<pid_t>] {
        let helper = Bundled.usbHelper
        let executable = helper.resolvingSymlinksInPath().path
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-ww", "-U", String(getuid()), "-o", "uid=,pid=,command="]
        let out = Pipe()
        task.standardOutput = out
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return [:] }
        let bytes = out.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return [:] }

        var devices: [String: Set<pid_t>] = [:]
        for line in String(decoding: bytes, as: UTF8.self).split(separator: "\n") {
            guard let (id, pid) = Self.attachment(line, uid: getuid(), helper: helper.path, boot: boot) else { continue }
            var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0,
                  String(cString: path) == executable else { continue }
            devices[id, default: []].insert(pid)
        }
        return devices
    }

    static func attachment(_ line: Substring, uid: uid_t, helper: String, boot: Boot) -> (String, pid_t)? {
        let columns = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        let prefix = "\(helper) attach --socket \(boot.socket) --pid \(boot.pid) "
        guard columns.count == 3, uid != 0, uid_t(columns[0]) == uid,
              let pid = pid_t(columns[1]), pid > 0, columns[2].hasPrefix(prefix) else { return nil }
        let id = String(columns[2].dropFirst(prefix.count))
        guard let choice = USBChoice("\(id) USB device"[...]), choice.id == id else { return nil }
        return (id, pid)
    }

    func attach(_ device: USBChoice, in boot: Boot, app: App) {
        guard !busy, !app.stopping, !app.restarting, Boot.current == boot else { return }
        busy = true
        let ask = NSAlert()
        ask.messageText = "Give \(device.name) to Linux?"
        ask.informativeText = "Linux gets exclusive access and can write to this device. Unmount any Mac volumes first, and don’t share a keyboard or mouse you need to control the Mac. macOS will ask for administrator approval."
        ask.addButton(withTitle: "Give to Linux")
        ask.addButton(withTitle: "Cancel")
        guard prompt(ask, app: app) == .alertFirstButtonReturn, Boot.current == boot,
              !app.stopping, !app.restarting else {
            busy = false
            return
        }

        let command = Self.attachCommand(device, uid: getuid(), helper: Bundled.usbHelper.path, boot: boot)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Self.authorize(command)
            DispatchQueue.main.async {
                switch result {
                case .authorized:
                    self.waitForCapture(device, in: boot, until: DispatchTime.now() + DispatchTimeInterval.seconds(20), app: app)
                case .cancelled:
                    self.busy = false
                case .failed(let message):
                    self.busy = false
                    self.report(message, app: app)
                }
            }
        }
    }

    static func attachCommand(_ device: USBChoice, uid: uid_t, helper: String, boot: Boot) -> String {
        func quote(_ word: String) -> String {
            "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        // launchctl places IOUSBHost in the Mac user's login session but
        // does not change the UID. SUDO_UID tells the stock helper which
        // credentials to drop to. The helper verifies the socket peer's PID
        // and UID and refuses a replacement device with another registry ID.
        // No root writes to user-selected files, and no output FDs left open
        // across the background launch to keep the authorization from ending.
        return "(trap '' HUP; exec /bin/launchctl asuser \(uid) /usr/bin/env SUDO_UID=\(uid) "
            + "\(quote(helper)) attach --socket \(quote(boot.socket)) --pid \(boot.pid) \(quote(device.id))) "
            + "</dev/null >/dev/null 2>&1 &"
    }

    private enum Authorization { case authorized, cancelled, failed(String) }

    private static func authorize(_ command: String) -> Authorization {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        // Pass the command as data, not AppleScript source. USB-provided
        // product names never enter the privileged command or script.
        task.arguments = ["-e", "on run argv",
                          "-e", "do shell script (item 1 of argv) with administrator privileges with prompt \"Underlay wants to give a USB device to Linux.\"",
                          "-e", "end run", "--", command]
        let out = Pipe()
        task.standardOutput = FileHandle.nullDevice
        task.standardError = out
        do { try task.run() } catch { return .failed(error.localizedDescription) }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        if task.terminationStatus == 0 { return .authorized }
        let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if message.hasSuffix("(-128)") { return .cancelled }
        return .failed(message.isEmpty ? "Couldn’t authorize USB handoff." : message)
    }

    private func waitForCapture(_ device: USBChoice, in boot: Boot, until deadline: DispatchTime, app: App) {
        guard Boot.current == boot, !app.stopping, !app.restarting else { busy = false; return }
        if attached(in: boot)[device.id] != nil { busy = false; return }
        guard DispatchTime.now() < deadline else {
            busy = false
            report("Couldn’t confirm that Linux took \(device.name). Check that it’s still plugged in and its Mac volumes are unmounted, then try again.", app: app)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) {
            self.waitForCapture(device, in: boot, until: deadline, app: app)
        }
    }

    func detach(_ selection: Set<String>, in boot: Boot, app: App) {
        guard !busy, Boot.current == boot else { return }
        let targets = attached(in: boot).filter { selection.contains($0.key) }
        guard !targets.isEmpty else { return }
        busy = true
        defer { busy = false }
        let ask = NSAlert()
        ask.alertStyle = .warning
        ask.messageText = targets.count == 1 ? "Take Back USB Device?" : "Take Back \(targets.count) USB Devices?"
        ask.informativeText = "Eject any mounted volumes in Linux first. Taking a device back is like unplugging it, not unmounting it."
        ask.addButton(withTitle: "Take Back")
        ask.addButton(withTitle: "Cancel")
        guard prompt(ask, app: app) == .alertFirstButtonReturn, Boot.current == boot else { return }
        let current = attached(in: boot)
        var failed = false
        for (id, pids) in targets {
            for pid in pids.intersection(current[id] ?? []) {
                if kill(pid, SIGTERM) != 0, errno != ESRCH { failed = true }
            }
        }
        if failed { report("Couldn’t take back one or more USB devices.", app: app) }
    }

    private func report(_ message: String, app: App) {
        let alert = NSAlert()
        alert.messageText = "USB Devices"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        _ = prompt(alert, app: app)
    }

    private func prompt(_ alert: NSAlert, app: App) -> NSApplication.ModalResponse {
        if app.guestVisible, !app.options.windowed { app.parkGuest() }
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        NSApp.activate()
        return alert.runModal()
    }
}
