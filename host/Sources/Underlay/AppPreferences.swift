import SwiftUI

/// A single lifetime for preferences shared by every machine, including
/// the empty library. Opening Settings never selects or creates a disk.
final class AppPreferences: ObservableObject {
    private let d = UserDefaults.standard
    var onPrefs: () -> Void = {}
    var onPointers: () -> Void = {}
    var onHUD: () -> Void = {}
    var diagnostics: () -> Diagnostics? = { nil }
    var onLogs: () -> Void = {}
    var onDisplays: () -> Void = {}

    @Published var clipToLinux: Bool { didSet { Config.clipboardToLinux = clipToLinux } }
    @Published var clipToMac: Bool { didSet { Config.clipboardToMac = clipToMac } }
    @Published var forwardPorts: Bool { didSet { Config.forwardPorts = forwardPorts } }
    @Published var openOnMac: Bool { didSet { Config.openOnMac = openOnMac } }
    @Published var macApps = MacApps.all
    @Published var noticesOnMac = Notices.enabled { didSet { Notices.enabled = noticesOnMac } }
    @Published var mediaInLinux = Media.enabled { didSet { if mediaInLinux != Media.enabled { Media.enabled = mediaInLinux } } }
    @Published var commandStatus = Bundled.terminal.status
    @Published var commandFailure: String?
    @Published var followTimeZone: Bool { didSet { d.set(followTimeZone, forKey: "followTimeZone"); onPrefs() } }
    @Published var naturalTrackpad: Bool {
        didSet {
            guard naturalTrackpad != Config.naturalTrackpad else { return }
            Config.naturalTrackpad = naturalTrackpad
            onPrefs()
        }
    }
    @Published var naturalMouse: Bool {
        didSet {
            guard naturalMouse != Config.naturalMouse else { return }
            Config.naturalMouse = naturalMouse
            onPrefs()
        }
    }
    @Published var macStylePointers: Bool {
        didSet {
            guard macStylePointers != Config.macStylePointers else { return }
            Config.macStylePointers = macStylePointers
            onPointers()
        }
    }
    @Published var edgeBar: Bool { didSet { d.set(edgeBar, forKey: "edgeBar") } }
    @Published var hud: Bool { didSet { d.set(hud, forKey: "hud"); onHUD() } }
    @Published var startAtLogin: Bool { didSet { if startAtLogin != Config.startAtLogin { Config.startAtLogin = startAtLogin } } }

    @Published private(set) var access = RequiredAccess.current()
    /// As the app's settings have them, for every machine without its own.
    @Published var defaultDisplays = Screens.connected(defaults: true)
    @Published var newDisplayOwner = Screens.newOwner { didSet { Screens.newOwner = newDisplayOwner } }

    init() {
        let flag = { (key: String, value: Bool) in UserDefaults.standard.object(forKey: key) as? Bool ?? value }
        clipToLinux = Config.clipboardToLinux
        clipToMac = Config.clipboardToMac
        forwardPorts = Config.forwardPorts
        openOnMac = Config.openOnMac
        followTimeZone = flag("followTimeZone", true)
        naturalTrackpad = Config.naturalTrackpad
        naturalMouse = Config.naturalMouse
        macStylePointers = Config.macStylePointers
        hud = d.bool(forKey: "hud")
        edgeBar = flag("edgeBar", true)
        startAtLogin = Config.startAtLogin
    }

    func give(_ display: String, to owner: Owner) {
        Screens.setDefaultOwner(owner, of: display)
        defaultDisplays = Screens.connected(defaults: true)
        onDisplays()
    }

    func refresh() {
        let all = Screens.connected(defaults: true)
        if !ConnectedDisplay.same(all, defaultDisplays) { defaultDisplays = all }
        let h = d.bool(forKey: "hud")
        if h != hud { hud = h }
    }

    func refreshCommand() {
        let status = Bundled.terminal.status
        if commandStatus != status {
            commandStatus = status
            commandFailure = nil
        }
    }

    func installCommand() {
        commandFailure = Bundled.terminal.install()
        refreshCommand()
    }

    func refreshPermissions() {
        setAccess(.current())
    }

    func setAccess(_ now: RequiredAccess) {
        if now != access { access = now }
    }

    func addApp(in window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose Mac apps to show in the Linux launcher."
        let add = { [weak self] (r: NSApplication.ModalResponse) in
            guard r == .OK, let self else { return }
            panel.urls.forEach(MacApps.add)
            self.macApps = MacApps.all
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: add) } else { add(panel.runModal()) }
    }
}

extension ConnectedDisplay {
    static func same(_ a: [ConnectedDisplay], _ b: [ConnectedDisplay]) -> Bool {
        a.map(\.id) == b.map(\.id) && a.map(\.owner) == b.map(\.owner) && a.map(\.screen.frame) == b.map(\.screen.frame)
    }
}

/// These preferences are shared across machines.
struct IntegrationsTab: View {
    @ObservedObject var model: AppPreferences

    var body: some View {
        SettingsPage {
            SettingsGroup("Clipboard") {
                Toggle("Mac to Linux", isOn: $model.clipToLinux)
                Toggle("Linux to Mac", isOn: $model.clipToMac)
            }
            SettingsGroup("Network") {
                Toggle(isOn: $model.forwardPorts) {
                    Text("Forward Linux ports to localhost")
                    Text("Applies to ports 1024 and above on the shared network.")
                }
            }
            SettingsGroup("Mac apps") {
                Toggle("Open Linux links and shared files on the Mac", isOn: $model.openOnMac)
                if model.openOnMac {
                    ForEach(model.macApps) { app in
                        HStack {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path)).resizable().frame(width: 22, height: 22)
                            Text(app.name)
                            Spacer()
                            Button {
                                MacApps.remove(app.id)
                                model.macApps = MacApps.all
                            } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("Remove")
                            .accessibilityLabel("Remove \(app.name)")
                        }
                    }
                    LabeledContent("Show Mac apps in the Linux launcher") {
                        Button("Add App…") { model.addApp(in: NSApp.keyWindow) }
                    }
                }
            }
            SettingsGroup("Notifications and media") {
                Toggle("Show Linux notifications on the Mac", isOn: $model.noticesOnMac)
                Toggle(isOn: $model.mediaInLinux) {
                    Text("Control Music and Spotify from Linux")
                    Text("Share the track title, artist and album with Linux.")
                }
            }

        }
    }
}

struct TerminalCommandRow: View {
    @ObservedObject var model: AppPreferences

    private var detail: String {
        if let failure = model.commandFailure { return failure }
        switch model.commandStatus {
        case .available: return "Install the underlay command in /usr/local/bin on this Mac."
        case .installed: return Bundled.terminal.link.path
        case .occupied: return "Another file already exists at \(Bundled.terminal.link.path)."
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "terminal").font(.system(size: 19)).foregroundStyle(Theme.text2)
            VStack(alignment: .leading, spacing: 3) {
                Text("Run Linux commands from Terminal").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
                Text(detail).font(.system(size: 12)).foregroundStyle(model.commandFailure == nil ? Theme.text2 : Theme.red)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            switch model.commandStatus {
            case .available:
                Button("Install…", action: model.installCommand).ubutton(.secondary, .small)
            case .installed:
                Text("Installed").font(.callout).foregroundStyle(Theme.text2)
            case .occupied:
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([Bundled.terminal.link])
                }.ubutton(.secondary, .small)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshCommand()
        }
    }
}

struct GeneralTab: View {
    @State private var report: Diagnostics?
    @ObservedObject var model: AppPreferences

    var body: some View {
        SettingsPage {
            SettingsGroup("On this Mac") {
                Toggle("Open Underlay at login", isOn: $model.startAtLogin)
                Toggle("Show the toolbar in full screen", isOn: $model.edgeBar)
            }
            SettingsGroup("All machines") {
                Toggle("Use the Mac’s time zone", isOn: $model.followTimeZone)
                Toggle(isOn: $model.naturalTrackpad) {
                    Text("Trackpad: natural scrolling")
                    Text("Trackpad content follows your fingers.")
                }
                Toggle(isOn: $model.naturalMouse) {
                    Text("Mouse: natural scrolling")
                    Text("Wheel content follows the wheel. Off is standard scrolling.")
                }
            }
            SettingsGroup("Trackpad & Mice", note: "When Behave like the Mac is off, raw input is passed to Linux.") {
                Toggle(isOn: $model.macStylePointers) {
                    Text("Behave like the Mac")
                    Text("Acceleration and momentum scrolling come from macOS. KDE Plasma only.")
                }
            }
            if Bundled.isBundle {
                SettingsGroup("Terminal") {
                    TerminalCommandRow(model: model)
                }
            }
            SettingsGroup("Diagnostics") {
                Toggle("Show frame statistics", isOn: $model.hud)
                LabeledContent("Diagnostic report") {
                    Button("Review…") { report = model.diagnostics() }
                }
                LabeledContent("Logs") {
                    Button("Show in Finder") { model.onLogs() }
                }
            }
        }
        .sheet(item: $report) { DiagnosticPreview(report: $0) }
    }
}

/// Keep the in-guest overlay and the library's shortcut reference in sync.
enum GuestShortcut: String {
    case switchSystem = "H", settings = ",", window = "W", display = "D", statistics = "F"
    case suspend = "S", restart = "R", power = "Q"

    static let navigation: [Self] = [.switchSystem, .window, .settings, .display, .statistics]
    static let machine: [Self] = [.suspend, .restart, .power]

    var title: String {
        switch self {
        case .switchSystem: "Switch between Linux and macOS"
        case .window: "Toggle Full Screen"
        case .settings: "Open Settings"
        case .display: "Switch the display under the pointer"
        case .statistics: "Toggle Frame Statistics"
        case .suspend: "Suspend"
        case .restart: "Restart"
        case .power: "Power Off and Quit"
        }
    }

    var keys: Keys { Keys(keys: ["⌃", "⌥", "⌘", rawValue]) }
}

struct KeysTab: View {
    let practice: (() -> Void)?

    private func group(_ title: String, _ shortcuts: [GuestShortcut], practice: (() -> Void)? = nil) -> some View {
        SettingsGroup(title, link: practice == nil ? nil : "Practice Switching", action: practice) {
            ForEach(shortcuts, id: \.self) { shortcut in
                LabeledContent {
                    shortcut.keys
                } label: {
                    Text(shortcut.title)
                    if shortcut == .display { Text("Requires multiple displays in full screen.") }
                }
            }
        }
    }

    var body: some View {
        SettingsPage {
            group("Navigation", GuestShortcut.navigation, practice: practice)
            group("Machine", GuestShortcut.machine)
        }
    }
}
