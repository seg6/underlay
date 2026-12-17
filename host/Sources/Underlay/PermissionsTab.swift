import AVFoundation
import SwiftUI

/// A grant allows Underlay to use a device. Sharing the camera still
/// requires a separate action in the running machine.
struct RequiredAccess: Equatable {
    let keys: Bool
    let microphone: AVAuthorizationStatus
    let camera: AVAuthorizationStatus

    static func current() -> Self {
        Self(keys: Permissions.keys, microphone: AVCaptureDevice.authorizationStatus(for: .audio),
             camera: AVCaptureDevice.authorizationStatus(for: .video))
    }

    var granted: Bool { keys && microphone == .authorized && camera == .authorized }

    func status(_ item: Permissions.Privacy) -> AVAuthorizationStatus {
        switch item {
        case .accessibility: keys ? .authorized : .notDetermined
        case .microphone: microphone
        case .camera: camera
        }
    }
}

private struct AccessAction: View {
    let item: Permissions.Privacy
    let status: AVAuthorizationStatus
    var manage = true
    let refresh: () -> Void
    @State private var waiting = false
    @State private var askedForKeys = false

    var body: some View {
        switch status {
        case .authorized:
            Text("Allowed").foregroundStyle(.secondary)
            if manage { Button("Manage…") { Permissions.openPrivacySettings(item) } }
        case .restricted:
            Text("Restricted by macOS").foregroundStyle(.secondary)
        case .notDetermined where !askedForKeys:
            Button("Allow…") {
                if item == .accessibility {
                    askedForKeys = true
                    Permissions.askKeys()
                } else {
                    waiting = true
                    AVCaptureDevice.requestAccess(for: item == .camera ? .video : .audio) { _ in
                        DispatchQueue.main.async {
                            waiting = false
                            refresh()
                        }
                    }
                }
            }
            .disabled(waiting)
            .accessibilityLabel("Allow \(item.rawValue)")
        default:
            Button("Open System Settings…") { Permissions.openPrivacySettings(item) }
                .accessibilityLabel("Open \(item.rawValue) in System Settings")
        }
    }
}

extension Permissions.Privacy {
    var detail: String {
        switch self {
        case .accessibility: "Send shortcuts like ⌘Tab and ⌘Space to Linux."
        case .microphone: "Let Linux apps use the Mac’s microphone."
        case .camera: "Camera access stays off until you enable it in Sharing."
        }
    }
}

struct AccessSetup: View {
    @ObservedObject var model: LibraryModel
    let access: RequiredAccess

    var body: some View {
        VStack(spacing: 18) {
            Mark(size: 62)
            Text("Set up macOS access").accessibilityAddTraits(.isHeader)
                .font(.system(size: 28, weight: .bold)).foregroundStyle(Theme.text)
            Text("Allow these permissions if you want system shortcuts, microphone and camera sharing.")
                .font(.system(size: 14)).foregroundStyle(Theme.text2)
            Card {
                ForEach(Permissions.Privacy.allCases, id: \.self) { item in
                    CardRow(title: item.rawValue, note: item.detail, first: item == .accessibility) {
                        AccessAction(item: item, status: access.status(item), manage: false) {
                            model.refreshAccess()
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            if access.camera == .restricted || access.microphone == .restricted {
                Note("Contact your Mac administrator to remove the restriction.")
            }
            if model.asking {
                Button("Cancel Setup") { model.cancelNew() }
                    .ubutton(.secondary).keyboardShortcut(.cancelAction)
            }
        }
        .frame(width: 586)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.ink)
    }
}

struct PermissionsTab: View {
    @ObservedObject private var touch = Touch.shared
    @ObservedObject var model: AppPreferences
    let machineName: String?
    let openSharing: () -> Void

    var body: some View {
        SettingsPage {
            SettingsGroup("macOS access", note: model.access.granted ? nil :
                "These permissions are optional for creating or importing a machine; allow them when you want the related features.") {
                ForEach(Permissions.Privacy.allCases, id: \.self) { item in
                    LabeledContent {
                        AccessAction(item: item, status: model.access.status(item), refresh: model.refreshPermissions)
                    } label: {
                        Text(item.rawValue)
                        Text(item.detail)
                    }
                }
            }
            SettingsGroup("Authentication") {
                Toggle(isOn: $touch.enabled) {
                    Text("Use Touch ID in Linux")
                    Text(touch.available
                         ? "Unlock the screen and approve administrator requests."
                         : "Set up Touch ID on this Mac first.")
                }
                .disabled(!touch.available && !touch.enabled)
            }
            if let machineName {
                Button(action: openSharing) {
                    Label("Sharing for \(machineName)", systemImage: "folder")
                }
                .ubutton(.secondary, .small)
            }
        }
    }
}
