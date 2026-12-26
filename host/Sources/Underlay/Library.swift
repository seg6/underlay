// The library: the app's one window. Every Linux the app keeps is in its
// sidebar; the one chosen shows as it was left, with one button to start
// it or go to it, and its own settings in tabs beside that. A new Linux
// is asked for in one sheet and set up here, where it can be watched,
// while the Mac stays the user's. With no Linux yet the window asks which.
// The app's own settings are a page of the same window.
//
// One guest runs in a run of the app. Until it does, the machine chosen
// here is the current one (Machines.use), so its tabs change its own
// settings; once one runs, the others can be looked at and started, which
// powers the running one off and opens the app again on them.
import AppKit
import SwiftUI
import Combine

// Invalidate old work even if previews are switched straight back on.
final class PreviewSession {
    static var current = PreviewSession()
    private let lock = NSLock()
    private var cancelled = false

    var active: Bool { lock.withLock { !cancelled } }
    func cancel() { lock.withLock { cancelled = true } }

    func save(_ png: Data, to url: URL) throws {
        try lock.withLock {
            if !cancelled { try png.write(to: url, options: .atomic) }
        }
    }
}

/// The questions the app asks in an alert.
enum Ask {
    static func text(_ title: String, _ text: String, field: String? = nil, button: String, destructive: Bool = false) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: button).hasDestructiveAction = destructive
        alert.addButton(withTitle: "Cancel")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        if let field {
            input.stringValue = field
            alert.accessoryView = input
            alert.window.initialFirstResponder = input
        }
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return input.stringValue
    }

    static func failed(_ what: String, _ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = what
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }
}

final class LibraryModel: ObservableObject {
    enum Tab: Int, CaseIterable {
        case overview, sharing, resources, displays, snapshots

        var title: String { ["Overview", "Sharing", "Resources", "Displays", "Snapshots"][rawValue] }
    }

    enum Pane { case machine, settings }
    enum Run { case off, starting, running, suspended, stopping }

    /// What the sheet for a new Linux has in it.
    struct Draft {
        var distro = Distro.arch
        var image: URL?
        var desktop = Desktop.plasma
        var name = FirstAccount.nameProblem(NSUserName()) == nil ? NSUserName() : ""
        var password = ""
        var again = ""
        var autologin = true
        var encrypt = false

        func acceptsDiskKey(_ key: DiskCreation?) -> Bool {
            if image != nil { return key == nil }
            return encrypt == (key != nil)
        }

        /// Why the account will not do; "" when it is only unfinished.
        var problem: String? {
            if image != nil { return nil }
            if let why = FirstAccount.nameProblem(name) { return why }
            if password.isEmpty { return "" }
            if password.utf8.count > 1024 { return "Use a shorter password (up to 1,024 bytes)." }
            if password.contains("\0") { return "The password contains an unsupported character." }
            if password.contains(where: \.isNewline) { return "Remove the line break from the password." }
            if password != again { return again.isEmpty ? "" : "The passwords don’t match." }
            return nil
        }
    }

    /// A Linux being made: its disk first, then its own first start.
    struct Setup {
        enum Phase: Equatable { case disk, cancelling, firstBoot, failed(String) }

        var machine: String
        var source: String
        var desktop: Desktop
        var imported: Bool
        var phase = Phase.disk
        var progress = 0.0
        var status = "Getting ready"
        var automatic = true
        var boot = FirstBoot.booting
        var installLog: String?

        // Retrying keeps the machine id. Bind the callbacks to this one
        // write, too, until the worker returns (including after cancel).
        private(set) var writer: UUID?

        mutating func beginWrite() -> UUID? {
            guard writer == nil else { return nil }
            switch phase {
            case .disk, .failed: break
            case .firstBoot, .cancelling: return nil
            }
            let id = UUID()
            writer = id
            phase = .disk
            progress = 0
            status = "Preparing the disk"
            return id
        }

        mutating func finishWrite(_ id: UUID) -> Bool {
            guard writer == id else { return false }
            writer = nil
            return true
        }
    }

    // A missing grant blocks provisioning, never access to an existing disk.
    var readAccess: () -> RequiredAccess? = RequiredAccess.current
    @Published private(set) var missingAccess: RequiredAccess?

    func refreshAccess() {
        let now = readAccess()
        if let now { preferences.setAccess(now) }
        let missing = now.flatMap { $0.granted ? nil : $0 }
        if missingAccess != missing {
            if missing != nil, let practice, !practice.replay { practice.state = .init() }
            missingAccess = missing
        }
    }

    private func canCreate() -> Bool {
        refreshAccess()
        guard missingAccess != nil else { return true }
        if !asking, !machines.isEmpty || pane == .settings { showSettings(.permissions) }
        return false
    }

    @Published var machines: [Machine] = []
    /// The machine being dragged to a new place in the list.
    @Published var dragging: String?
    @Published var selected: String?
    @Published var pane = Pane.machine
    @Published var tab = Tab.overview
    enum SettingsTab: CaseIterable {
        case general, permissions, integrations, displays, shortcuts
        var title: String {
            switch self {
            case .general: "General"
            case .permissions: "Permissions"
            case .integrations: "Integrations"
            case .displays: "Display Defaults"
            case .shortcuts: "Shortcuts"
            }
        }

        var subtitle: String {
            switch self {
            case .general: "Startup and behavior on this Mac"
            case .permissions: "Access for Underlay and all machines"
            case .integrations: "Connections between macOS and all Linux machines"
            case .displays: "Applies to machines without a custom layout"
            case .shortcuts: "Hold ⌃⌥⌘ in Linux to see these shortcuts"
            }
        }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .permissions: "hand.raised"
            case .integrations: "arrow.left.arrow.right"
            case .displays: "display.2"
            case .shortcuts: "keyboard"
            }
        }
    }
    @Published var settingsTab = SettingsTab.general
    @Published var settingsMenuOpen = false
    /// The machine this run of the app has a guest for, and how it is.
    @Published var guest: String?
    @Published var run = Run.off
    @Published var draft = Draft()
    enum Provisioning { case distribution, configuration }
    @Published private(set) var provisioning: Provisioning?
    var asking: Bool { provisioning != nil }
    @Published var setup: Setup?
    @Published var previews: [String: NSImage] = [:]
    @Published private(set) var practice: ShortcutPractice?

    func beginOnboarding(defaults: UserDefaults = .standard) {
        guard machines.isEmpty, guest == nil, practice == nil,
              !defaults.bool(forKey: ShortcutPractice.preference) else { return }
        practice = ShortcutPractice(replay: false)
    }

    func stagePractice() {
        guard staged else { return }
        practice = ShortcutPractice(replay: false)
    }

    func replayShortcut() {
        guard !asking, setup == nil else { return }
        practice = ShortcutPractice(replay: true)
    }

    func finishPractice(_ session: ShortcutPractice, success: Bool, defaults: UserDefaults = .standard) {
        guard practice === session, session.replay || (success && missingAccess == nil) else { return }
        if success {
            guard session.state.released else { return }
            if !staged { defaults.set(true, forKey: ShortcutPractice.preference) }
        }
        session.end()
        practice = nil
    }

    @Published var snapshots: [DiskSnapshot] = []
    let preferences = AppPreferences()
    /// Settings wired to this process and its guest.
    @Published private(set) var settings: SettingsModel?
    /// The active editor stays wired to the guest. Inspecting a different
    /// machine never redirects that guest's controls or restart action.
    @Published private var otherSettings: SettingsModel?
    var editor: SettingsModel? { selected == current ? settings : otherSettings }
    /// The machine this process boots.
    private(set) var current: String?

    func neighbor(of id: String, offset: Int) -> String? {
        guard let index = machines.firstIndex(where: { $0.id == id }),
              machines.indices.contains(index + offset) else { return nil }
        return machines[index + offset].id
    }

    func shift(_ id: String, offset: Int) {
        guard let neighbor = neighbor(of: id, offset: offset),
              let index = machines.firstIndex(where: { $0.id == neighbor }) else { return }
        move(id, to: index)
        dropped()
    }
    let offered = Distro.offered
    /// Pictures of the window are being taken: nothing is read from disk.
    var staged = false
    private var afterCancellation: (() -> Void)?
    private var account: FirstAccount?
    private var diskCreation: DiskCreation?

    /// Start the current machine with the screen, or behind the library
    /// for a first start; go to the running one; and the rest.
    var onStart: () -> Void = {}
    var onStartBehind: (FirstAccount?) -> Void = { _ in }
    var onGo: () -> Void = {}
    var onStop: () -> Void = {}
    var onSuspend: () -> Void = {}
    var onRestart: () -> Void = {}
    /// Power the guest off, if one runs, and open the app again on this
    /// machine with these arguments.
    var onReopen: (Machine, [String]) -> Void = { _, _ in }
    var wire: (SettingsModel) -> Void = { _ in }
    /// Ask for the guest's screen as it is now, into `previews`.
    var onPicture: () -> Void = {}
    /// The guest of this run, as the app has it.
    var state: () -> (guest: String?, run: Run) = { (nil, .off) }

    /// For pictures of the window: what it shows, with nothing behind it.
    func stage(_ machines: [Machine], selected: String?, guest: String? = nil, run: Run = .off, setup: Setup? = nil) {
        staged = true
        readAccess = { nil }
        refreshAccess()
        settingsMenuOpen = false
        practice = nil
        self.machines = machines
        self.selected = selected
        self.guest = guest
        self.run = run
        self.setup = setup
        current = selected
        pane = .machine
        provisioning = nil
        settings = chosen.map { SettingsModel(target: $0) }
    }

    var chosen: Machine? { machines.first { $0.id == selected } }
    var editable: Bool { selected != nil && editor?.target.id == selected && setup == nil }
    var running: Machine? { run == .off ? nil : machines.first { $0.id == guest } }

    func load() {
        guard !staged else { return }
        refreshAccess()
        Machines.prune(keeping: setup?.machine)
        if !Config.previews { forgetPreviews() }
        reload()
        if let guest, current == nil {
            // Opened over a running guest: its machine is the current one.
            current = guest
            makeSettings()
        }
        let wanted = guest ?? UserDefaults.standard.string(forKey: "machine")
        select(machines.first { $0.id == wanted }?.id ?? machines.first?.id)
    }

    func reload() {
        guard !staged else { return }
        let all = Machines.all.filter { $0.installed || $0.id == setup?.machine }
        // Not under a drag: the list then is in the order being made.
        if all != machines, dragging == nil { machines = all }
        if Config.previews {
            for m in all where previews[m.id] == nil {
                if let image = NSImage(contentsOf: m.preview) { previews[m.id] = image }
            }
        }
        if let s = selected, !all.contains(where: { $0.id == s }) { select(all.first?.id) }
    }

    /// Screen previews are off: what was kept in memory and on disk goes.
    func forgetPreviews() {
        PreviewSession.current.cancel()
        PreviewSession.current = PreviewSession()
        previews = [:]
        var failure: Error?
        for m in Machines.all {
            do { try FileManager.default.removeItem(at: m.preview) }
            catch CocoaError.fileNoSuchFile { continue }
            catch { failure = error }
        }
        if let failure { Ask.failed("Couldn’t remove all screen previews", failure) }
    }

    /// A machine dragged in the list goes to `to`; the others close up.
    func move(_ id: String, to: Int) {
        guard let from = machines.firstIndex(where: { $0.id == id }) else { return }
        let to = max(0, min(machines.count - 1, to))
        guard to != from else { return }
        withAnimation(.easeOut(duration: 0.15)) {
            machines.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        }
    }

    /// The drag is over: the list's order is the one kept.
    func dropped() {
        dragging = nil
        guard !staged else { return }
        Machines.order = machines.map(\.id)
    }

    func select(_ id: String?) {
        settingsMenuOpen = false
        selected = id
        pane = .machine
        guard let id, !staged else { return }
        if guest == nil, setup == nil || setup?.machine == id, current != id {
            Machines.use(id)
            current = id
            makeSettings()
        }
        otherSettings = id != current ? chosen.map { SettingsModel(target: $0) } : nil
        if !editable { tab = .overview }
        snapshots = chosen?.snapshots ?? []
    }

    /// Settings never retarget the machine being inspected. Only an
    /// explicit action from a guest window should select the running VM.
    func showSettings(_ section: SettingsTab? = nil) {
        guard !asking, practice == nil else { return }
        settingsMenuOpen = false
        if let section { settingsTab = section }
        preferences.refreshCommand()
        pane = .settings
    }

    func showMachine(_ destination: Tab? = nil, fromGuest: Bool = false) {
        guard !asking, practice == nil else { return }
        settingsMenuOpen = false
        if fromGuest, let guest { select(guest) }
        if let destination, editable { tab = destination }
        pane = .machine
    }

    private func makeSettings() {
        let s = SettingsModel()
        wire(s)
        settings = s
    }

    /// Once a second while the window shows.
    func refresh() {
        guard !staged else { return }
        refreshAccess()
        // A drag let go of outside the list says nothing: it is over once
        // no button is held.
        if dragging != nil, NSEvent.pressedMouseButtons == 0 { dropped() }
        let now = state()
        if now.guest != guest { guest = now.guest }
        if now.run != run { run = now.run }
        reload()
        preferences.refresh()
        settings?.refresh()
        otherSettings?.refresh()
        refreshPreview()
    }

    func refreshPreview() {
        guard run == .running || run == .starting, let guest, selected == guest,
              pane == .machine, !asking else { return }
        if let setup {
            guard setup.machine == guest, setup.phase == .firstBoot else { return }
        } else if tab != .overview { return }
        onPicture()
    }

    // MARK: Starting and stopping

    func start() {
        guard let m = chosen, setup == nil else { return }
        if guest == m.id, run != .off { return onGo() }
        if let r = running {
            guard Ask.text("Start \(m.name)?", "Save your work in \(r.name) first. Only one machine can run at a time.", button: "Power Off and Start") != nil else { return }
            return onReopen(m, ["--start"])
        }
        if guest != nil { return onReopen(m, ["--start"]) }
        guest = m.id
        run = .starting
        if let automatic = m.pendingAutologin, let desktop = m.desktop.flatMap(Desktop.init(name:)) {
            preferences.refreshCommand()
            setup = Setup(machine: m.id, source: m.kind?.source ?? m.name, desktop: desktop,
                          imported: false, phase: .firstBoot, automatic: automatic)
            onStartBehind(nil)
        } else {
            onStart()
        }
    }

    func powerOff() {
        run = .stopping
        onStop()
    }

    // MARK: A new Linux

    var canOpenPicker: Bool {
        practice == nil && !asking && setup == nil && (!machines.isEmpty || pane == .settings)
    }

    func cancelNew() {
        provisioning = nil
        draft = Draft()
    }

    func new(_ distro: Distro? = nil, image: URL? = nil) {
        guard provisioning != .configuration else { return }
        settingsMenuOpen = false
        guard setup == nil, canCreate() else { return }
        // Browsing distributions must leave a running machine alone. Only
        // hand off the chosen source, before collecting any credentials.
        guard distro != nil || image != nil else {
            provisioning = .distribution
            return
        }
        if let guest, let active = machines.first(where: { $0.id == guest }) {
            if running != nil {
                guard Ask.text("Power off \(active.name)?", "Save your work before setting up another machine. Only one machine can run at a time.",
                               button: "Power Off and Continue") != nil else { return }
            }
            if let image { onReopen(active, ["--new-image", image.path]) }
            else if let distro { onReopen(active, ["--new-distro", distro.rawValue]) }
            return
        }
        var d = Draft()
        d.distro = distro ?? offered.first ?? .arch
        d.image = image
        d.desktop = d.distro.desktops[0]
        draft = d
        provisioning = .configuration
    }

    func chooseImage(in window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Use"
        panel.message = "Choose a raw or qcow2 disk image of an arm64 Linux system. Underlay makes a copy and leaves the original unchanged."
        let use = { [weak self] (r: NSApplication.ModalResponse) in
            guard r == .OK, let url = panel.url else { return }
            self?.new(image: url)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: use) } else { use(panel.runModal()) }
    }

    func create(encryption: DiskCreation? = nil, resources: (cpus: Int, memoryMiB: Int)? = nil) {
        guard practice == nil, provisioning != .distribution, setup == nil, guest == nil, draft.problem == nil, draft.acceptsDiskKey(encryption), canCreate() else { return }
        let d = draft
        diskCreation = d.image == nil ? encryption : nil
        let m = Machines.create(name: d.image == nil ? d.distro.short : "Linux")
        Machines.use(m.id)
        current = m.id
        Machines.update {
            if let resources {
                $0.cpus = resources.cpus
                $0.memoryMiB = resources.memoryMiB
            }
            $0.distro = d.image == nil ? d.distro.rawValue : nil
            $0.desktop = d.image == nil ? "\(d.desktop)" : nil
            $0.importing = d.image?.path
            $0.pendingAutologin = d.image == nil ? d.autologin : nil
        }
        // A disk image of the user's has its own account.
        makeSettings()
        account = d.image != nil ? nil : FirstAccount(name: d.name, password: d.password, autologin: d.autologin,
                                                      desktop: d.desktop, host: Machines.current.hostName, distro: d.distro)
        draft = Draft()
        provisioning = nil
        preferences.refreshCommand()
        setup = Setup(machine: m.id, source: d.image == nil ? d.distro.source : "the disk image",
                      desktop: d.image == nil ? d.desktop : .none, imported: d.image != nil)
        reload()
        selected = m.id
        pane = .machine
        tab = .overview
        prepare()
    }

    func prepare() {
        guard var s = setup, current == s.machine, guest == nil, let write = s.beginWrite() else { return }
        setup = s
        ImageBuild.begin()
        let encryption = diskCreation
        var shown = ""
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                try Bundled.prepareDisk(encryption: encryption) { fraction, status in
                    // A report per megabyte; the window needs one per change.
                    let text = "\(Int(fraction * 100)) \(status)"
                    guard text != shown else { return }
                    shown = text
                    DispatchQueue.main.async { [self] in
                        guard setup?.writer == write, setup?.phase == .disk else { return }
                        setup?.progress = fraction
                        setup?.status = status
                    }
                }
                DispatchQueue.main.async { [self] in
                    guard setup?.finishWrite(write) == true else { return }
                    guard setup?.phase == .disk else { return discardCancelled() }
                    reload()
                    makeSettings()
                    guest = setup?.machine
                    run = .starting
                    if let encryption { DiskLock.shared.created(encryption) }
                    diskCreation = nil
                    let first = account
                    account = nil
                    if setup?.imported == true {
                        // It asks for its account on its own console.
                        setup = nil
                    } else {
                        setup?.phase = .firstBoot
                        setup?.automatic = first?.autologin ?? true
                    }
                    onStartBehind(first)
                }
            } catch {
                DispatchQueue.main.async { [self] in
                    guard setup?.finishWrite(write) == true else { return }
                    guard setup?.phase == .disk else { return discardCancelled() }
                    setup?.phase = .failed(error.localizedDescription)
                }
            }
        }
    }

    /// The guest's first start has set itself up.
    func setupDone(machine: String) {
        guard setup?.phase == .firstBoot, setup?.machine == machine, guest == machine,
              current == machine, run != .stopping else { return }
        // The driver reported at boot predates the package install.
        Machines.update {
            $0.pendingAutologin = nil
            if setup?.desktop != Desktop.none { $0.mesa = nil }
        }
        Bridge.post("mesa-refresh", [])
        // Desktop installation can add polkit and screen locker PAM files
        // after the agent first asks for the Mac's preferences.
        Touch.shared.resend()
        setup = nil
        reload()
        NSApp.requestUserAttention(.informationalRequest)
    }

    /// Closing the library while copying must not exit mid-write. A disk
    /// that has already booted belongs to the user and is never discarded.
    func cancelWriteBeforeQuit(_ done: @escaping () -> Void) -> Bool {
        guard setup?.writer != nil else { return false }
        afterCancellation = done
        cancelSetup()
        return true
    }

    func cancelSetup() {
        guard let s = setup, s.phase != .firstBoot, s.phase != .cancelling else { return }
        account = nil
        diskCreation = nil
        setup?.phase = .cancelling
        if s.phase == .disk {
            ImageBuild.cancel()
        } else {
            discardCancelled()
        }
    }

    // The builder uses Machines.current throughout. Keep it selected until
    // the worker has stopped writing, even if a copy was already in flight.
    private func discardCancelled() {
        guard let s = setup, s.phase == .cancelling, s.writer == nil else { return }
        setup = nil
        current = nil
        settings = nil
        Machines.discard(s.machine)
        reload()
        select(machines.first?.id)
        let done = afterCancellation
        afterCancellation = nil
        done?()
    }

    // MARK: Looking after one

    func rename() {
        guard let m = chosen, let name = Ask.text("Rename \(m.name)", "The Linux hostname will stay the same.",
                                                  field: m.name, button: "Rename") else { return }
        Machines.rename(m.id, to: name)
        Machines.renamed()
        reload()
    }

    func duplicate() {
        guard let m = chosen, canCreate() else { return }
        do { _ = try Machines.duplicate(m.id) } catch { Ask.failed("Couldn’t duplicate \(m.name)", error) }
        reload()
    }

    func delete() {
        guard let m = chosen, guest != m.id, setup?.machine != m.id else { return }
        guard Ask.text("Delete \(m.name)?", "This permanently deletes the disk (\(Config.gigabytes(m.diskUsedBytes))) and all snapshots.",
                       button: "Delete", destructive: true) != nil else { return }
        do { try Machines.delete(m.id) } catch { Ask.failed("Couldn’t delete \(m.name)", error); return }
        if current == m.id { current = nil; settings = nil }
        previews[m.id] = nil
        reload()
        select(machines.first?.id)
    }

    func takeSnapshot() {
        guard let m = chosen, let name = Ask.text("Take a snapshot of \(m.name)", "Name this copy of the disk.",
                                                  field: "Snapshot", button: "Take Snapshot") else { return }
        do { try m.takeSnapshot(named: name) } catch { Ask.failed("Couldn’t take the snapshot", error) }
        snapshots = m.snapshots
    }

    func restore(_ s: DiskSnapshot) {
        guard let m = chosen, Ask.text("Restore \(s.name)?", "This replaces the disk for \(m.name). Changes made since this snapshot will be lost.",
                                       button: "Restore", destructive: true) != nil else { return }
        do { try m.restore(s) } catch { Ask.failed("Couldn’t restore \(m.name)", error) }
    }

    func delete(_ s: DiskSnapshot) {
        guard let m = chosen, Ask.text("Delete the snapshot \(s.name)?", "The current disk for \(m.name) will stay unchanged.", button: "Delete",
                                       destructive: true) != nil else { return }
        m.delete(s)
        snapshots = m.snapshots
    }
}

// MARK: The window

private enum Layout {
    static let size = NSSize(width: 1040, height: 680)
    static let sidebar: CGFloat = 222
    static let minimum = NSSize(width: 870, height: 550)
}

final class LibraryWindow: NSObject, NSWindowDelegate {
    let model = LibraryModel()
    let window: NSWindow
    var onClose: () -> Void = {}

    override init() {
        window = NSWindow(contentRect: NSRect(origin: .zero, size: Layout.size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.title = "Underlay"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.backgroundColor = Theme.inkNS
        // Keep the title bar reachable even on a short display.
        let host = NSHostingController(rootView: LibraryView(model: model, window: window))
        host.sizingOptions = []
        window.contentViewController = host
        window.setContentSize(Layout.size)
        window.contentMinSize = Layout.minimum
        // Wherever it was left, it comes to the Space that is in front.
        window.collectionBehavior = [.moveToActiveSpace]
        window.delegate = self
        if !window.setFrameUsingName("Library", force: true) { window.center() }
        fitToScreen()
        window.setFrameAutosaveName("Library")
    }

    var isVisible: Bool { window.isVisible }

    func show() {
        model.refresh()
        if window.isMiniaturized { window.deminiaturize(nil) }
        fitToScreen()
        window.makeKeyAndOrderFront(nil)
    }

    private func fitToScreen() {
        guard let screen = window.screen ?? NSScreen.main else { return }
        if !screen.visibleFrame.intersects(window.frame) { window.center() }
        let visible = screen.visibleFrame
        window.contentMinSize = NSSize(width: min(Layout.minimum.width, visible.width),
                                      height: min(Layout.minimum.height, visible.height))
        let next = WindowPlacement.fit(window.frame, in: visible)
        if next != window.frame { window.setFrame(next, display: false) }
    }

    func windowDidChangeScreen(_ notification: Notification) { fitToScreen() }
    func windowDidResignKey(_ notification: Notification) { model.settingsMenuOpen = false }
    func windowWillClose(_ notification: Notification) {
        model.settingsMenuOpen = false
        if let practice = model.practice, practice.replay { model.finishPractice(practice, success: false) }
        onClose()
    }
}

private struct LibraryView: View {
    @ObservedObject var model: LibraryModel
    let window: NSWindow
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        GeometryReader { area in
            let width = max(Layout.minimum.width, area.size.width)
            let height = max(Layout.minimum.height, area.size.height)
            ScrollView([.horizontal, .vertical]) {
                contents.frame(width: width, height: height, alignment: .top)
            }
        }
        .background(Theme.ink)
        .tint(Theme.accent)
        .ignoresSafeArea()
        .onReceive(tick) { _ in if window.isVisible, !window.isMiniaturized { model.refresh() } }
    }

    @ViewBuilder private var contents: some View {
        if let practice = model.practice, practice.replay || model.missingAccess == nil {
            ShortcutPracticePage(practice: practice, window: window) { success in
                model.finishPractice(practice, success: success)
            }
        } else {
            library
        }
    }

    private var library: some View {
        ZStack {
            Group {
                if model.machines.isEmpty && model.pane == .machine {
                    if let missing = model.missingAccess {
                        AccessSetup(model: model, access: missing)
                    } else {
                        Welcome(model: model, window: window)
                    }
                } else {
                    HStack(spacing: 0) {
                        Sidebar(model: model)
                        Rectangle().fill(Theme.line).frame(width: 1)
                        Group {
                            if model.pane == .settings {
                                AppSettings(model: model, settings: model.preferences)
                            } else if let s = model.setup, s.machine == model.selected {
                                SetupPage(model: model, setup: s).id(s.machine)
                            } else if let m = model.chosen {
                                MachinePage(model: model, machine: m)
                            }
                        }
                        .frame(maxWidth: 980, maxHeight: .infinity, alignment: .topLeading)
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .disabled(model.asking)
            .allowsHitTesting(!model.settingsMenuOpen)
            .accessibilityHidden(model.asking)
            if model.settingsMenuOpen {
                Color.clear.contentShape(Rectangle()).onTapGesture { model.settingsMenuOpen = false }
                    .overlay(alignment: .bottomLeading) {
                        SettingsMenu(model: model)
                            .padding(.leading, 10).padding(.bottom, 56)
                    }
            }
            if model.asking {
                Color(hex: 0x08090B).opacity(0.6).onTapGesture {}
                if let missing = model.missingAccess {
                    AccessSetup(model: model, access: missing)
                } else if model.provisioning == .distribution {
                    Welcome(model: model, window: window).background(Theme.ink)
                } else {
                    NewLinux(model: model)
                }
            }
        }

    }
}

private struct Sidebar: View {
    @ObservedObject var model: LibraryModel

    @State private var overAdd = false
    @State private var overSettings = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Machines").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text3)
                    .padding(.leading, 10)
                Spacer()
                Button { model.new() } label: {
                    Image(systemName: "plus").font(.system(size: 13, weight: .medium))
                        .frame(width: 26, height: 26)
                        .background(overAdd ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(Theme.text2)
                .onHover { overAdd = $0 }.disabled(!model.canOpenPicker)
                .help("New Machine (⌘N)").accessibilityLabel("New Machine")
            }
            if model.machines.isEmpty {
                Spacer()
            } else {
                ScrollViewReader { scroller in
                    ScrollView {
                        MachineRows(model: model).padding(.bottom, 6)
                    }
                    .onChange(of: model.selected) { _, id in
                        guard let id else { return }
                        withAnimation(.easeOut(duration: 0.15)) { scroller.scrollTo(id) }
                    }
                }
            }
            Button { model.settingsMenuOpen.toggle() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "gearshape").font(.system(size: 15))
                    Text("Settings").font(.system(size: 13, weight: .medium))
                    Spacer()
                    if model.missingAccess != nil {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .help("Review Permissions")
                    }
                    Image(systemName: model.settingsMenuOpen ? "chevron.down" : "chevron.up")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.text3)
                }
                .padding(.horizontal, 10).frame(height: 36)
                .foregroundStyle(Theme.text)
                .background(model.settingsMenuOpen || overSettings || model.pane == .settings
                            ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).onHover { overSettings = $0 }
        }
        .padding(.horizontal, 12).padding(.top, 42).padding(.bottom, 12)
        .frame(width: Layout.sidebar, alignment: .topLeading)
        .background(Theme.side)
    }
}

/// Keep navigation anchored to the footer even when the machine list scrolls.
private struct SettingsMenu: View {
    @ObservedObject var model: LibraryModel
    @State private var highlighted: LibraryModel.SettingsTab?
    @FocusState private var focused: Bool
    private let tabs = LibraryModel.SettingsTab.allCases

    var body: some View {
        VStack(spacing: 2) {
            ForEach(tabs, id: \.self) { tab in
                if tab == .shortcuts { Divider().padding(.horizontal, 6).padding(.vertical, 4) }
                Button { model.showSettings(tab) } label: {
                    HStack(spacing: 9) {
                        Image(systemName: tab.symbol).frame(width: 17)
                        Text(tab.title)
                        Spacer()
                        if tab == .permissions, model.missingAccess != nil {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(model.pane == .settings && model.settingsTab == tab ? Theme.accent : Theme.text)
                    .padding(.horizontal, 10).frame(height: 32)
                    .background(highlighted == tab ? Theme.line : .clear, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { highlighted = tab }
                    else if highlighted == tab { highlighted = nil }
                }
            }
        }
        .padding(6).frame(width: Layout.sidebar - 20)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(Theme.edge))
        .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
        .focusable().focusEffectDisabled().focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.escape) { model.settingsMenuOpen = false; return .handled }
        .onKeyPress(keys: [.upArrow, .downArrow]) { key in
            let down = key.key == .downArrow
            let current = highlighted.flatMap { tabs.firstIndex(of: $0) } ?? (down ? -1 : 0)
            highlighted = tabs[(current + (down ? 1 : -1) + tabs.count) % tabs.count]
            return .handled
        }
        .onKeyPress(keys: [.space, .return]) { _ in
            model.showSettings(highlighted)
            return .handled
        }
    }
}

struct MachineRows: View {
    @ObservedObject var model: LibraryModel
    @FocusState private var focused: String?

    private func step(from id: String, offset: Int, reorder: Bool) -> KeyPress.Result {
        guard let next = model.neighbor(of: id, offset: offset) else { return .ignored }
        if reorder {
            model.shift(id, offset: offset)
        } else {
            focused = next
            model.select(next)
        }
        return .handled
    }

    private func state(_ m: Machine) -> (String, Badge.Tone) {
        if let setup = model.setup, setup.machine == m.id {
            return setup.needsAttention ? ("Needs attention", .off) : ("Setting up", .busy)
        }
        guard model.guest == m.id else { return ("Off", .off) }
        switch model.run {
        case .off: return ("Off", .off)
        case .starting: return ("Starting", .busy)
        case .running: return ("Running", .on)
        case .suspended: return ("Suspended", .busy)
        case .stopping: return ("Powering off", .busy)
        }
    }

    /// One row and the gap after it, as the first row measures.
    @State private var pitch: CGFloat = 53
    /// Where the dragged row started, and how far it is drawn from the
    /// place the list now gives it, so it stays under the pointer.
    @State private var start = 0
    @State private var lift: CGFloat = 0

    /// Dragging a row up or down the list moves it there.
    private func reorder(_ id: String) -> some Gesture {
        // Measured in the window: the row itself moves under the drag.
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { v in
                if model.dragging != id {
                    model.dragging = id
                    start = model.machines.firstIndex { $0.id == id } ?? 0
                }
                model.move(id, to: start + Int((v.translation.height / pitch).rounded()))
                let now = model.machines.firstIndex { $0.id == id } ?? start
                lift = v.translation.height - CGFloat(now - start) * pitch
            }
            .onEnded { _ in
                withAnimation(.easeOut(duration: 0.15)) { lift = 0 }
                model.dropped()
            }
    }

    private func label(_ m: Machine, selected: Bool, word: String, tone: Badge.Tone) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return HStack(spacing: 10) {
            DistroMark(distro: m.distro, size: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(m.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                Text(word).font(.system(size: 11.5)).foregroundStyle(Theme.text2)
            }
            Spacer(minLength: 0)
            if tone != .off { Circle().fill(tone == .on ? Theme.green : Theme.accent).frame(width: 7, height: 7) }
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .background(selected ? Theme.line : .clear, in: shape)
        // Draw focus inside the row so the scroll view can't clip it.
        .overlay {
            if focused == m.id { shape.strokeBorder(Theme.accent, lineWidth: 1.5) }
        }
        .contentShape(Rectangle())
    }

    private func row(_ m: Machine) -> some View {
        let selected = model.pane == .machine && model.selected == m.id
        let (word, tone) = state(m)
        // A button would keep the mouse to itself and prevent dragging.
        return label(m, selected: selected, word: word, tone: tone)
            .onTapGesture { model.select(m.id) }
            .gesture(reorder(m.id))
            .focusable().focusEffectDisabled()
            .focused($focused, equals: m.id)
            .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                step(from: m.id, offset: key.key == .upArrow ? -1 : 1, reorder: key.modifiers.contains(.option))
            }
            .onKeyPress(.space) { model.select(m.id); return .handled }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(m.name)
            .accessibilityValue(word)
            .accessibilityHint("Use arrow keys to select and Option with arrow keys to reorder.")
            .accessibilityAction(named: "Move up") { model.shift(m.id, offset: -1) }
            .accessibilityAction(named: "Move down") { model.shift(m.id, offset: 1) }
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { model.select(m.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(model.machines) { m in
                let dragging = model.dragging == m.id
                row(m)
                    .id(m.id)
                    .background(GeometryReader { g in
                        Color.clear.onAppear { if m.id == model.machines.first?.id { pitch = g.size.height + 3 } }
                    })
                    .offset(y: dragging ? lift : 0)
                    .scaleEffect(dragging ? 1.02 : 1)
                    .shadow(color: .black.opacity(dragging ? 0.35 : 0), radius: 8, y: 3)
                    .zIndex(dragging ? 1 : 0)
            }
        }
    }
}

/// A page's top: what it is, how it is, and what can be done.
struct PageHead<Actions: View>: View {
    let distro: String?
    let name: String
    let line: String
    let badge: (String, Badge.Tone)?
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 14) {
            DistroMark(distro: distro, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 10) {
                    Text(name).font(.system(size: 21, weight: .bold)).foregroundStyle(Theme.text).lineLimit(1).help(name)
                    if let badge { Badge(text: badge.0, tone: badge.1) }
                }
                Text(line).font(.system(size: 13)).foregroundStyle(Theme.text2).lineLimit(1)
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) { actions }.fixedSize()
        }
    }
}

extension LibraryModel.Tab {
    var symbol: String {
        switch self {
        case .overview: "rectangle.grid.2x2"
        case .sharing: "folder"
        case .resources: "slider.horizontal.3"
        case .displays: "display"
        case .snapshots: "clock.arrow.circlepath"
        }
    }
}

private struct MachineTabs: View {
    @Binding var selection: LibraryModel.Tab

    var body: some View {
        HStack(spacing: 4) {
            ForEach(LibraryModel.Tab.allCases, id: \.self) { tab in
                let selected = selection == tab
                Button { selection = tab } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tab.symbol).font(.system(size: 12, weight: .medium))
                        Text(tab.title).font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                    }
                    .foregroundStyle(selected ? Theme.text : Theme.text2)
                    .frame(maxWidth: .infinity).frame(height: 32)
                    .background(RoundedRectangle(cornerRadius: 7).fill(selected ? Theme.raised : .clear))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? Theme.edge : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3).background(Theme.side, in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct MachinePage: View {
    @ObservedObject var model: LibraryModel
    let machine: Machine

    private var mine: Bool { model.guest == machine.id && model.run != .off }

    private var badge: (String, Badge.Tone) {
        guard mine else { return ("Off", .off) }
        switch model.run {
        case .starting: return ("Starting", .busy)
        case .suspended: return ("Suspended", .busy)
        case .stopping: return ("Powering off", .busy)
        default: return ("Running", .on)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            PageHead(distro: machine.distro, name: machine.name, line: machine.summary,
                     badge: badge) {
                Menu {
                    if mine, model.run == .running, model.setup == nil {
                        Button("Suspend Linux") { model.onSuspend() }
                        Divider()
                    }
                    Button("Rename…") { model.rename() }
                    Button("Duplicate") { model.duplicate() }.disabled(mine || model.setup != nil)
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([machine.disk]) }
                    Divider()
                    Button("Delete…", role: .destructive) { model.delete() }.disabled(mine)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.raised))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.edge, lineWidth: 1))
                .help("Machine Actions").accessibilityLabel("Machine Actions")
                if mine {
                    Button { model.powerOff() } label: { Label("Power Off", systemImage: "power") }
                        .ubutton(.secondary).disabled(model.run == .stopping)
                    Button { model.onGo() } label: { Label(model.run == .suspended ? "Resume" : "Open Linux", systemImage: model.run == .suspended ? "play" : "arrow.up.right") }
                        .ubutton(.primary).keyboardShortcut(model.settingsMenuOpen ? nil : .defaultAction).disabled(model.run == .stopping)
                } else {
                    Button { model.start() } label: { Label(machine.pendingAutologin == nil ? "Start" : "Resume Setup", systemImage: "play.fill") }
                        .ubutton(.primary).keyboardShortcut(model.settingsMenuOpen ? nil : .defaultAction).disabled(model.setup != nil)
                }
            }
            if model.editable, let editor = model.editor {
                MachineTabs(selection: $model.tab)
                RestartNote(preferences: model.preferences, model: editor, machineName: machine.name)
            } else {
                Divider()
            }
            switch model.editable ? model.tab : .overview {
            case .overview: Overview(model: model, machine: machine, mine: mine)
            case .sharing: model.editor.map { SharingTab(preferences: model.preferences, openPermissions: { model.showSettings(.permissions) }, model: $0) }
            case .resources: model.editor.map { MachineTab(model: $0) }
            case .displays: model.editor.map { DisplaysTab(model: $0, openDefaults: { model.showSettings(.displays) }) }
            case .snapshots: SnapshotsPage(model: model, machine: machine, mine: mine)
            }
        }
        .padding(.horizontal, 32).padding(.top, 26).padding(.bottom, 24)
    }
}

private struct Overview: View {
    @ObservedObject var model: LibraryModel
    let machine: Machine
    let mine: Bool

    private var frame: NSImage? { model.previews[machine.id] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let mesa = machine.oldMesa {
                    let version = Machine.oldestMesa.map(String.init).joined(separator: ".")
                    CardRow(symbol: "exclamationmark.triangle", title: mesa == "none" ? "Vulkan driver missing" : "Update Mesa \(mesa)",
                            note: "Install Mesa \(version) or later in Linux for accelerated graphics.", first: true) {}
                        .background(Theme.redSoft, in: RoundedRectangle(cornerRadius: 10))
                }
                if let editor = model.editor, model.editable {
                    MachineSummary(model: model, editor: editor, machine: machine, mine: mine)
                } else {
                    ScreenPreview(image: frame, distro: machine.distro, dimmed: !mine)
                        .aspectRatio(1.6, contentMode: .fit).frame(maxHeight: 340)
                    if let running = model.running {
                        Note("Starting \(machine.name) will shut down \(running.name).")
                    }
                }
                if !Config.previews { Note("Screen previews are off.") }
            }
        }
    }
}

private struct MachineSummary: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var editor: SettingsModel
    let machine: Machine
    let mine: Bool

    private func title(_ text: String, opens tab: LibraryModel.Tab) -> some View {
        Button { model.showMachine(tab) } label: {
            HStack(spacing: 6) {
                Text(text).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.text3)
            }
        }.buttonStyle(.plain)
    }

    private func item(_ symbol: String, _ label: String, _ value: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).frame(width: 17)
            Text(label)
            Spacer(minLength: 4)
            Text(value).fontWeight(.medium).foregroundStyle(Theme.text)
        }
        .font(.system(size: 13)).foregroundStyle(Theme.text2)
        .padding(.horizontal, 14).frame(maxHeight: .infinity).frame(minHeight: 37)
    }

    private var running: MachineSettings? { mine ? editor.booted : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .top, spacing: 22) {
                VStack(alignment: .leading, spacing: 10) {
                    title("Resources", opens: .resources)
                    Card {
                        item("cpu", "Processors", "\(running?.cpus ?? Int(editor.cpus))")
                        Divider()
                        item("memorychip", "Memory", "\((running?.memoryMiB ?? Int(editor.memoryGB) * 1024) / 1024) GB")
                        Divider()
                        item("internaldrive", "Disk", "\(running.map { Int($0.diskBytes >> 30) } ?? editor.diskGB) GB")
                        Divider()
                        item("network", "Network", (running == nil ? editor.bridgeInterface : running?.bridgeInterface) ?? "Shared")
                        Divider()
                        item("lock", "Encryption", machine.encryptedVolume == nil ? "Off" : "On")
                    }
                }
                .frame(width: 228)
                .layoutPriority(1)
                Button { model.start() } label: {
                    ScreenPreview(image: model.previews[machine.id], distro: machine.distro, dimmed: !mine)
                        .aspectRatio(1.6, contentMode: .fit)
                }
                .buttonStyle(.plain)
                .disabled(mine ? model.run == .stopping : model.setup != nil)
                .help(mine ? "Open Linux" : "Start \(machine.name)")
            }
            VStack(alignment: .leading, spacing: 10) {
                title("Sharing", opens: .sharing)
                Button { model.showMachine(.sharing) } label: {
                    SharingSummary(editor: editor, preferences: model.preferences)
                }.buttonStyle(.plain)
            }
        }
    }
}

private struct SharingSummary: View {
    @ObservedObject var editor: SettingsModel
    @ObservedObject var preferences: AppPreferences
    @ObservedObject var camera = CameraSharing.shared

    private func device(_ symbol: String, _ name: String, _ state: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 17)).frame(width: 22).foregroundStyle(Theme.text2)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
                Text(state).font(.system(size: 12)).foregroundStyle(Theme.text2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 18)
    }

    var body: some View {
        let count = (editor.booted?.shares ?? editor.shares).count
        let shared = camera.shares(editor.target)
        Card {
            HStack(spacing: 0) {
                device("folder", "Shared folders", count == 0 ? "None" : "\(count) \(count == 1 ? "folder" : "folders")")
                Divider()
                device("video", "Camera", preferences.access.camera != .authorized ? "No access" : shared ? "Allowed" : "Off")
                Divider()
                device("mic", "Microphone", preferences.access.microphone == .authorized ? "Allowed" : "No access")
            }
            .frame(height: 36).padding(.vertical, 16)
        }
        .contentShape(Rectangle())
    }
}

private struct SnapshotsPage: View {
    @ObservedObject var model: LibraryModel
    let machine: Machine
    let mine: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Snapshots").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                    Note(mine ? "Power off \(machine.name) to take or restore a snapshot." : "Snapshots include the disk and exclude shared Mac folders.")
                }
                Spacer()
                Button { model.takeSnapshot() } label: { Label("Take Snapshot", systemImage: "plus") }
                    .ubutton(.secondary).disabled(mine)
            }
            if model.snapshots.isEmpty {
                Card {
                    VStack(spacing: 10) {
                        Image(systemName: "clock.arrow.circlepath").font(.system(size: 26)).foregroundStyle(Theme.text3)
                        Text("No snapshots").font(.system(size: 15, weight: .semibold))
                        Note("A snapshot lets you restore this disk after a change.")
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 40)
                }
            } else {
                ScrollView {
                    Card {
                        ForEach(Array(model.snapshots.enumerated()), id: \.element.id) { i, s in
                            CardRow(symbol: "clock.arrow.circlepath", title: s.name, note: s.date.formatted(date: .abbreviated, time: .shortened), first: i == 0) {
                                Button("Restore…") { model.restore(s) }.ubutton(.secondary, .small).disabled(mine)
                                Button("Delete…") { model.delete(s) }.ubutton(.careful, .small)
                            }
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: The app's own settings

private struct AppSettings: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var settings: AppPreferences

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                Image(systemName: model.settingsTab.symbol).font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Theme.accent).frame(width: 44, height: 44)
                    .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.settingsTab.title).font(.system(size: 21, weight: .bold)).foregroundStyle(Theme.text)
                    Text(model.settingsTab.subtitle).font(.system(size: 13)).foregroundStyle(Theme.text2)
                }
                Spacer()
                Button { model.showMachine() } label: {
                    Label(model.chosen?.name ?? "Library", systemImage: "chevron.left")
                        .lineLimit(1).truncationMode(.tail)
                }
                .ubutton(.secondary, .small).frame(maxWidth: 205, alignment: .trailing)
                .keyboardShortcut(model.settingsMenuOpen ? nil : .cancelAction)
            }
            Divider()
            if let running = model.running, let editor = model.settings, running.id == editor.target.id {
                RestartNote(preferences: model.preferences, model: editor, machineName: running.name)
            }
            Group {
                switch model.settingsTab {
                case .general: GeneralTab(model: settings)
                case .permissions:
                    PermissionsTab(model: settings, machineName: model.editable ? model.chosen?.name : nil) {
                        model.showMachine(.sharing)
                    }
                case .integrations: IntegrationsTab(model: settings)
                case .displays: DefaultDisplaysTab(model: settings)
                case .shortcuts: KeysTab(practice: model.setup == nil ? model.replayShortcut : nil)
                }
            }
            .id(model.settingsTab)
        }
        .padding(.horizontal, 32).padding(.top, 26).padding(.bottom, 24)
    }
}
