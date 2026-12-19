import SwiftUI

struct USBChoice: Identifiable {
    let id: String
    let name: String

    // Only the canonical device ID reaches the shell. Neither the name
    // provided by the device nor any part of it belongs in the command.
    init?(_ line: Substring) {
        let fields = line.split(separator: " ", maxSplits: 1)
        guard fields.count == 2,
              fields[0].wholeMatch(of: #/[0-9a-f]{4}:[0-9a-f]{4}@[0-9a-f]{8}-[0-9a-f]{16}/#) != nil else { return nil }
        id = String(fields[0])
        name = String(fields[1]).trimmingCharacters(in: .whitespaces)
    }

    func command(helper: URL, socket: URL, pid: pid_t) -> String {
        func quote(_ path: String) -> String {
            "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return "sudo " + quote(helper.path) + " attach --socket " + quote(socket.path) + " --pid \(pid) " + id
    }

    // The same port and product may now refer to a replacement.
    // Ask the user to select it again instead of silently retargeting.
    func current(in devices: [USBChoice]) -> USBChoice? {
        devices.first { $0.id == id }
    }

    static func scan() throws -> [USBChoice] {
        let process = Process()
        process.executableURL = Bundled.usbHelper
        process.arguments = ["list"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
        return String(decoding: bytes, as: UTF8.self).split(separator: "\n").compactMap(USBChoice.init)
    }
}

struct USBSection: View {
    let socket: URL?
    @State private var choices: [USBChoice]?
    @State private var scanning = false
    @State private var failure: String?
    @State private var copied: String?

    @MainActor private func refresh(_ socket: URL, copying selection: USBChoice? = nil) {
        scanning = true
        copied = nil
        failure = nil
        let clipboardVersion = NSPasteboard.general.changeCount
        Task {
            defer { scanning = false }
            do {
                let devices = try await Task.detached { try USBChoice.scan() }.value
                guard socket == Bundled.usbSocket else { return }
                choices = devices
                guard let selection else { return }
                guard let process = Bundled.usbProcess, process.isRunning else {
                    failure = "The machine stopped. Start it again before sharing a device."
                    return
                }
                guard let device = selection.current(in: devices) else {
                    failure = "The device disconnected. Reconnect it and select it again."
                    return
                }
                let clipboard = NSPasteboard.general
                guard clipboard.changeCount == clipboardVersion else {
                    failure = "The clipboard changed. Copy the command again."
                    return
                }
                let command = device.command(helper: Bundled.usbHelper, socket: socket, pid: process.processIdentifier)
                clipboard.clearContents()
                if clipboard.setString(command, forType: .string) { copied = device.id }
            } catch {
                guard socket == Bundled.usbSocket else { return }
                choices = nil
                failure = "Couldn’t list USB devices. " + error.localizedDescription
            }
        }
    }

    var body: some View {
        SettingsGroup("USB devices (Experimental)", note: socket == nil ? nil :
            "Unmount Mac volumes first. Use USB Devices in the menu bar to attach with administrator approval or take a device back. In Terminal, use sudo to attach and Control-C to release. USB audio and video aren’t supported.") {
            if let socket {
                if let failure {
                    Text(failure).foregroundStyle(.secondary)
                } else if let choices, choices.isEmpty {
                    Text("No external USB devices found.").foregroundStyle(.secondary)
                }
                ForEach(choices ?? []) { device in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(device.name).lineLimit(1)
                            Text(device.id).font(.callout.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(copied == device.id ? "Copied" : "Copy Attach Command") {
                            refresh(socket, copying: device)
                        }.disabled(scanning)
                    }
                }
                Button(scanning ? "Looking for Devices…" : choices == nil ? "Find USB Devices" : "Refresh Devices") {
                    refresh(socket)
                }.disabled(scanning)
            } else {
                Text("Start this machine to share a USB device.").foregroundStyle(.secondary)
            }
        }
        .onChange(of: socket) {
            choices = nil
            copied = nil
            failure = nil
        }
    }
}
