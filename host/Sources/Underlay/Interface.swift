// What the app shows of itself: an item in the menu bar (seen whenever
// macOS is in front, as the guest's screens cover the bar), the library
// (Library.swift), a main menu while it is in front, the list of the
// app's keys over the guest while Ctrl-Option-Command is held, and a bar
// at the top of the guest's screen with the way back to the Mac.
import AppKit
import SwiftUI

extension App: NSMenuDelegate, NSMenuItemValidation {
    /// While the guest is in front nothing of macOS shows and nothing of
    /// it answers: no Dock, no menu bar, and with process switching off no
    /// Cmd-Tab and no Mission Control, whose keys and trackpad gestures
    /// are the guest's then. The app's own chords are the way out.
    static let guestPresentation: NSApplication.PresentationOptions =
        [.hideDock, .hideMenuBar, .disableProcessSwitching]

    func setupStatusItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Brand.menuBarImage()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    /// The guest of this run as the library says it.
    var guestState: (guest: String?, run: LibraryModel.Run) {
        guard launched else { return (nil, .off) }
        let id = options.bundled ? Machines.current.id : "development"
        guard vm?.isRunning == true else { return (id, stopping ? .off : .starting) }
        if stopping { return (id, .stopping) }
        if sleep.paused { return (id, .suspended) }
        return (id, agentUp ? .running : .starting)
    }

    /// Every Linux with what can be done with it, then the app's own.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        menu.removeAllItems()
        let chord: NSEvent.ModifierFlags = [.control, .option, .command]
        let add = { (title: String, action: Selector, key: String, symbol: String, to: NSMenu) -> NSMenuItem in
            let i = to.addItem(withTitle: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = key.isEmpty ? [] : chord
            i.target = self
            i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            return i
        }
        let (guest, run) = guestState
        let all = options.bundled ? Machines.all.filter(\.installed) : [Machines.current]
        if let m = all.first(where: { $0.id == guest }), run != .off {
            let word = run == .running ? "running for " + Self.since(bootedAt) : run == .suspended ? "suspended"
                : run == .stopping ? "powering off" : "starting"
            menu.addItem(withTitle: "\(m.name) (\(word))", action: nil, keyEquivalent: "")
            if run != .stopping {
                _ = add(run == .suspended ? "Resume Linux" : "Open Linux", #selector(menuGoToLinux),
                        "h", run == .suspended ? "play" : "arrow.up.right", menu)
            }
            if options.bundled, run == .running {
                _ = add(GuestAction.sharing.label, #selector(menuSharing), "", GuestAction.sharing.symbol, menu)
                _ = add(GuestAction.resources.label, #selector(menuResources), "", GuestAction.resources.symbol, menu)
            }
            if run == .running, library?.model.setup == nil {
                _ = add("Suspend Linux", #selector(menuSuspend), "s", "pause", menu)
            }
            if run != .stopping {
                _ = add("Restart", #selector(menuRestart), "r", "arrow.clockwise", menu)
                _ = add("Power Off", #selector(menuStop), "", "power", menu)
            }
            menu.addItem(.separator())
        }
        for m in all where m.id != guest || run == .off {
            add("Start \(m.name)", #selector(menuOpenMachine(_:)), "", "play", menu).representedObject = m.id
        }
        if options.bundled {
            if !all.isEmpty { menu.addItem(.separator()) }
            _ = add(GuestAction.library.label, #selector(menuLibrary), "", GuestAction.library.symbol, menu)
            if !all.isEmpty, !RequiredAccess.current().granted {
                _ = add("Review Permissions…", #selector(menuPermissions), "", "exclamationmark.triangle", menu)
            }
            _ = add("Settings…", #selector(menuSettings), launched ? "," : "", "gearshape", menu)
            _ = add("Show Logs", #selector(menuLogs), "", "doc.text", menu)
        }
        if canChangePresentation {
            let mode = GuestAction.presentation(windowed: options.windowed)
            _ = add(mode.label, #selector(toggleGuestPresentation), GuestShortcut.window.rawValue.lowercased(), mode.symbol, menu)
        }
        if launched {
            _ = add(UserDefaults.standard.bool(forKey: "hud") ? "Hide Frame Statistics" : "Show Frame Statistics",
                    #selector(menuHUD), "f", "waveform.path.ecg", menu)
        }
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: vm?.isRunning == true ? "Power Off Linux and Quit" : "Quit Underlay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        if vm?.isRunning == true {
            quit.keyEquivalent = "q"
            quit.keyEquivalentModifierMask = chord
        }
        quit.image = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: nil)
    }

    private static func since(_ date: Date) -> String {
        let minutes = Int(Date().timeIntervalSince(date)) / 60
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }

    @objc func menuGoToLinux() { goToLinux() }
    @objc func menuSuspend() { suspendGuest() }
    @objc func menuRestart() { restartGuest() }
    @objc func menuStop() {
        guard !stopping else { return }
        openAgain = options.bundled
        stop()
    }
    @objc func menuLibrary() { performGuestAction(.library) }
    @objc func menuSharing() { performGuestAction(.sharing) }
    @objc func menuResources() { performGuestAction(.resources) }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(menuNewMachine) { return library?.model.canOpenPicker == true }
        return true
    }

    @objc func menuNewMachine() {
        guard let model = library?.model, model.canOpenPicker else { return }
        model.new()
    }
    @objc func menuSettings() { showLibrary(settings: true) }
    @objc func menuPermissions() {
        showLibrary(settings: true)
        library?.model.showSettings(.permissions)
    }
    @objc func menuOpenMachine(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, let m = Machines.all.first(where: { $0.id == id }) else { return }
        guard launched else {
            // Nothing runs yet: this is the library's Start.
            showLibrary()
            library?.model.select(id)
            library?.model.start()
            return
        }
        if vm?.isRunning == true {
            let alert = NSAlert()
            alert.messageText = "Start \(m.name)?"
            alert.informativeText = "Save your work in \(Machines.current.name) first. Only one machine can run at a time."
            alert.addButton(withTitle: "Power Off and Start")
            alert.addButton(withTitle: "Cancel")
            // Asked over the guest's screens, which are put away for it.
            alertAboveGuest(alert)
            guard holdingGuest({ alert.runModal() }) == .alertFirstButtonReturn else { return }
        } else {
            NSApp.activate()
        }
        open(machine: m, with: ["--start"])
    }

    /// Powers the guest off and has the app open again on a machine.
    func open(machine m: Machine, with arguments: [String] = []) {
        Machines.select(m.id)
        openAgain = true
        openArguments = arguments
        if vm?.isRunning == true { stop() } else { NSApp.terminate(nil) }
    }

    /// At the app's end: a shell that waits for this process to be gone
    /// and opens the bundle again, which then reads the machine to run.
    func openAgainAfterExit() {
        guard openAgain, options.bundled, !options.background else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // A run on a folder of its own (a test) opens again on the same.
        var open = ["/usr/bin/open", "-n"]
        if let support = ProcessInfo.processInfo.environment["UNDERLAY_SUPPORT"] { open += ["--env", "UNDERLAY_SUPPORT=\(support)"] }
        open += [Bundle.main.bundlePath]
        let arguments = (options.windowed ? ["--windowed"] : []) + openArguments
        if !arguments.isEmpty { open += ["--args"] + arguments }
        p.arguments = ["-c", "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.2; done; exec \"$@\"", "sh"] + open
        try? p.run()
    }
    @objc func menuLogs() { showLogs() }
    @objc func menuHUD() { toggleHUD() }

    func toggleHUD() {
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: "hud"), forKey: "hud")
        for slot in windows.keys { showHUD(slot) }
    }

    func showLogs() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundled.underlaydLog, Bundled.consoleLog])
    }

    /// A menu bar of the app's own, for its own windows: with the guest in
    /// front there is none, so Cmd-Q and the rest reach Linux.
    func installMainMenu(_ on: Bool, guest: Bool = true) {
        guard on else { NSApp.mainMenu = nil; return }
        let main = NSMenu()
        let app = NSMenu()
        app.addItem(withTitle: "About Underlay", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        if guest {
            app.addItem(.separator())
            app.addItem(withTitle: "Settings…", action: #selector(menuSettings), keyEquivalent: ",").target = self
        }
        app.addItem(.separator())
        app.addItem(withTitle: vm?.isRunning == true ? "Power Off Linux and Quit" : "Quit Underlay",
                    action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(withTitle: "Underlay", action: nil, keyEquivalent: "").submenu = app
        if guest {
            let file = NSMenu(title: "File")
            file.addItem(withTitle: "New Machine…", action: #selector(menuNewMachine), keyEquivalent: "n").target = self
            main.addItem(withTitle: "File", action: nil, keyEquivalent: "").submenu = file
        }
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        main.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = window
        NSApp.mainMenu = main
    }

    /// Shows the library. With the guest in front, its screens are put
    /// away for it.
    func showLibrary(tab: LibraryModel.Tab? = nil, settings: Bool = false) {
        setupStatusItem()
        if library == nil {
            let l = LibraryWindow()
            l.model.state = { [weak self] in self?.guestState ?? (nil, .off) }
            let preferences = l.model.preferences
            preferences.onPrefs = { [weak self] in self?.prefs.resend() }
            preferences.onHUD = { [weak self] in self.map { app in app.windows.keys.forEach { app.showHUD($0) } } }
            preferences.diagnostics = { [weak self] in self?.diagnostics() }
            preferences.onLogs = { [weak self] in self?.showLogs() }
            preferences.onDisplays = { [weak self] in
                guard let self else { return }
                self.library?.model.settings?.refreshDisplays()
                self.library?.model.editor?.refreshDisplays()
                if self.launched { self.syncScreens() }
            }
            l.model.wire = { [weak self] s in
                s.onRestart = { [weak self] in self?.restartGuest() }
                s.onDisplays = { [weak self] in if self?.launched == true { self?.syncScreens() } }
                s.booted = self?.vm?.isRunning == true ? self?.bootedWith : nil
            }
            l.model.onStart = { [weak self] in self?.startLinux() }
            l.model.onStartBehind = { [weak self] account in
                self?.firstAccount = account
                self?.startLinux(behind: true)
            }
            l.model.onGo = { [weak self] in self?.goToLinux() }
            l.model.onSuspend = { [weak self] in self?.suspendGuest() }
            l.model.onStop = { [weak self] in self?.menuStop() }
            l.model.onRestart = { [weak self] in self?.restartGuest() }
            l.model.onPicture = { [weak self] in self?.keepPicture(save: false) }
            l.model.onReopen = { [weak self] m, arguments in self?.open(machine: m, with: arguments) }
            l.onClose = { [weak self] in self?.libraryClosed() }
            let now = guestState
            l.model.guest = now.guest
            l.model.run = now.run
            if !options.bundled { l.model.staged = true }
            // The headless integration driver has no user to present a
            // permission screen to. macOS still enforces the real grants.
            if options.background, remote != nil, ProcessInfo.processInfo.environment["UNDERLAY_SUPPORT"] != nil {
                l.model.readAccess = { nil }
            }
            l.model.load()
            if !options.background { l.model.beginOnboarding() }
            library = l
        }
        guard let library else { return }
        library.model.settings?.booted = vm?.isRunning == true ? bootedWith : nil
        connectShares()
        NSLog("Underlay: the library shows%@", settings ? ", on the settings" : "")
        if settings { library.model.showSettings() }
        else { library.model.showMachine(tab, fromGuest: tab != nil) }
        hideEscape()
        hideEdgeBar()
        if launched, !away, !options.windowed {
            settingsFromLinux = guestVisible && NSApp.isActive && !NSApp.isHidden
            keepPicture()
            away = true
            Gamepads.shared.focusChanged()
            windows.values.forEach { $0.view.input.releaseAll() }
            releasePointer()
            if settingsFromLinux { clipboard.leaving() }
            windows.values.forEach { $0.orderOut(nil) }
            NSApp.presentationOptions = []
            if NSApp.isHidden {
                // Unhiding brings back what was showing: put it away again
                // before anything is drawn.
                NSApp.unhideWithoutActivation()
                windows.values.forEach { $0.orderOut(nil) }
            }
        }
        installMainMenu(true, guest: options.bundled)
        guard !options.background else { return }
        NSApp.activate(ignoringOtherApps: true)
        library.show()
    }

    /// The first screen as it is now, for the library: shown there, and
    /// kept with the machine for when it is off.
    func keepPicture(save: Bool = true) {
        guard launched, options.bundled, vm?.isRunning == true, let display else { return }
        let machine = Machines.current
        display.picture { [weak self] image in
            guard let image else { return }
            // Small: it is shown at a few hundred points.
            let scale = min(1, 1320 / CGFloat(image.width))
            let size = NSSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            let small = NSImage(size: size, flipped: false) { rect in
                NSGraphicsContext.current?.imageInterpolation = .high
                NSGraphicsContext.current?.cgContext.draw(image, in: rect)
                return true
            }
            self?.library?.model.previews[machine.id] = small
            guard save else { return }
            DispatchQueue.global(qos: .utility).async {
                guard let tiff = small.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]) else { return }
                try? png.write(to: machine.preview, options: .atomic)
            }
        }
    }

    /// Closing a window never means Quit. Keep the menu bar available even
    /// before the first launch, and return only to a desktop we covered.
    func libraryClosed() {
        guard launched else { return }
        // A dialog of the Mac's has the screens: they come back once it is
        // answered, not under it.
        guard askingSystem == 0 else { return }
        guard away else {
            if options.windowed { installMainMenu(false) }
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.away, self.library?.isVisible != true else { return }
            self.away = false
            self.installMainMenu(false)
            guard self.settingsFromLinux, self.guestVisible, !self.stopping else {
                self.parkGuest()
                return
            }
            self.goToLinux()
        }
    }

    /// Keep the guest's windows and display links, but release all input
    /// before returning to macOS. Opening the library must not undo this.
    func parkGuest() {
        desktopReturn.cancel()
        parked = true
        settingsFromLinux = false
        // Give macOS control back before sending any guest key releases.
        NSApp.presentationOptions = []
        releasePointer()
        if sleep.paused {
            CameraSharing.shared.suspended = true
            library?.model.run = guestState.run
        }
        hideEscape()
        hideEdgeBar()
        windows.values.forEach { $0.orderOut(nil) }
        recordDesktop(.park)
        if library?.isVisible != true, NSApp.isActive { NSApp.hide(nil) }
        windows.values.forEach { $0.view.input.releaseAll() }
        Gamepads.shared.focusChanged()
        clipboard.leaving()
    }

    /// Only an explicit return to Linux releases a guest pause.
    func goToLinux() {
        guard launched, !options.background, !stopping, askingSystem == 0,
              NSApp.modalWindow == nil, library?.window.attachedSheet == nil else { return }
        if !options.windowed || windows.isEmpty {
            giveLinuxADisplay()
            syncScreens()
        }
        guard !windows.isEmpty else { return }
        away = false
        parked = false
        if library?.isVisible == true { library?.window.close() }
        installMainMenu(false)
        NSApp.presentationOptions = options.windowed ? [] : App.guestPresentation
        if sleep.paused {
            sleep.resume()
            recordDesktop(.resume)
            CameraSharing.shared.suspended = false
            library?.model.run = guestState.run
        }
        recordDesktop(.open)
        activateGuest()
        verifyReturn()
    }

    func activateGuest(recovering: Bool = false) {
        // Unhide before activation so the old Space's saved window order
        // cannot overwrite our selection. Leave sheets and alerts in front.
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        if let focus = windows.values.first(where: { $0.screen == NSScreen.main }) ?? windows.values.first {
            if options.windowed {
                if focus.isMiniaturized { focus.deminiaturize(nil) }
                if recovering { focus.recoverOnCurrentSpace() } else { focus.makeKeyAndOrderFront(nil) }
                focus.makeFirstResponder(focus.view)
            } else {
                GuestSpace.restore(Array(windows.values), focus: focus)
            }
        }
        // Already active when returning from the library. Otherwise
        // didBecomeActive restores display links, input and clipboard.
        if NSApp.isActive { cameBack() }
        else { NSApp.activate(ignoringOtherApps: true) }
    }

    /// An alert is shown above the guest's screens, which sit above the menu
    /// bar's own level: at the usual level an alert is behind them, where it
    /// cannot be clicked at all. AppKit puts an alert's window at the modal
    /// panel's level when its modal session starts, below the guest's
    /// screens, so the level is put back while the alert is up.
    func alertAboveGuest(_ alert: NSAlert) {
        let guest = windows.values.map(\.level).max() ?? .normal
        let level = NSWindow.Level(rawValue: max(guest.rawValue + 1, NSWindow.Level.mainMenu.rawValue + 2))
        alert.window.level = level
        alert.window.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .stationary]
        let keep = Timer(timeInterval: 0.05, repeats: true) { [weak alert] timer in
            guard let alert else {
                timer.invalidate()
                return
            }
            if alert.window.isVisible, alert.window.level != level { alert.window.level = level }
        }
        RunLoop.main.add(keep, forMode: .common)
    }

    /// Steps out of Linux for something that has to be clicked: an alert of
    /// the app's own, or a dialog of the Mac's such as an authorization.
    /// Where Linux is what shows it stays on screen, where it is (above the
    /// Mac's own windows), behind the dialog: an alert of the app's is
    /// raised over it, and a prompt of the Mac's is drawn at its own level,
    /// which is above everything. Asked from macOS, the guest's screens are
    /// put away as they are for the library, so the dialog is on the Mac's
    /// desktop and Linux does not cover it.
    func holdGuestForDialog() {
        guard !heldGuestForDialog, guestVisible, !options.windowed, !windows.isEmpty else { return }
        heldGuestForDialog = true
        // The guest's screens are what shows unless the app is hidden to macOS.
        dialogFromLinux = !NSApp.isHidden
        hideEscape()
        hideEdgeBar()
        windows.values.forEach { $0.view.input.releaseAll() }
        releasePointer()
        if !dialogFromLinux {
            away = true
            windows.values.forEach { $0.orderOut(nil) }
            NSApp.presentationOptions = []
            if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The person asked for macOS while a dialog was over Linux: the
    /// guest's screens go from behind it and stay away when it is answered,
    /// the dialog remaining where it is, on the Mac's desktop.
    func hideGuestUnderDialog() {
        guard heldGuestForDialog, dialogFromLinux else { return }
        dialogFromLinux = false
        away = true
        windows.values.forEach { $0.orderOut(nil) }
        NSApp.presentationOptions = []
    }

    /// Back into Linux, as it was, once that has been answered.
    func releaseGuestAfterDialog() {
        guard heldGuestForDialog else { return }
        heldGuestForDialog = false
        if dialogFromLinux {
            // The guest's screens were left where they were; under the
            // library if that is what took the screen meanwhile.
            guard library?.isVisible != true else { return }
            guard !stopping || vm?.isRunning == true else { return }
            NSApp.presentationOptions = options.windowed ? [] : App.guestPresentation
            windows.values.forEach { $0.orderFront(nil) }
            windows.keys.forEach(reattachLinks)
            windows.values.first { $0.screen == NSScreen.main }?.makeKey()
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard away else { return }
        away = false
        if library?.isVisible == true {
            // The library took the screens while the dialog was up: they wait
            // for it as they would have.
            away = true
            return
        }
        guard !stopping || vm?.isRunning == true else { return }
        NSApp.presentationOptions = options.windowed ? [] : App.guestPresentation
        // Asked from macOS: macOS keeps the front, and the guest's screens
        // stay away until Linux is next asked for, not opened by a click on
        // the dialog that was over the Mac's desktop.
        NSApp.hide(nil)
    }

    /// Something that has the person's attention is up — an alert of the
    /// app's own, or a prompt of the Mac's such as a fingerprint or an
    /// authorization: the guest takes no input for as long as it is, and
    /// asked from macOS its screens go too. Without this the app takes the
    /// front back while the dialog is up, and the click meant for it lands
    /// on Linux instead.
    func beginAskingSystem() {
        askingSystem += 1
        capture.suspended = true
        holdGuestForDialog()
    }

    /// One of those answered: back into Linux once the last of them is,
    /// unless the dialog was the Mac's.
    func endAskingSystem() {
        askingSystem = max(0, askingSystem - 1)
        guard askingSystem == 0 else { return }
        capture.suspended = false
        // Asked from macOS, the app stays hidden behind the dialog it put on
        // the Mac's desktop; Linux shows when it is next asked for.
        let linux = options.windowed || (!away && (heldGuestForDialog ? dialogFromLinux : true))
        releaseGuestAfterDialog()
        if linux { takeInput() }
    }

    /// Runs something that has the person's attention, for as long as it
    /// takes and no longer: for a dialog of the app's own, which is answered
    /// before it returns.
    @discardableResult
    func holdingGuest<T>(_ body: () -> T) -> T {
        beginAskingSystem()
        defer { endAskingSystem() }
        return body()
    }

    /// The guest's screens are in front again.
    func cameBack() {
        guard guestVisible, askingSystem == 0 else { return }
        // Every one of them: unhiding is left to bring back only what it
        // remembers, and with several displays that has not been all.
        windows.values.forEach { $0.orderFront(nil) }
        // Hiding the app can stop a view's display link just as ordering
        // its window out for the library does. Rebind once it is on screen.
        windows.keys.forEach(reattachLinks)
        // Not from under a window of the app's own that has them (an alert).
        if NSApp.keyWindow == nil, NSApp.modalWindow == nil {
            (windows.values.first { $0.screen == NSScreen.main } ?? windows.values.first)?.makeKeyAndOrderFront(nil)
        }
        windows.values.forEach { $0.makeFirstResponder($0.view) }
        takePointer()
        Gamepads.shared.focusChanged()
        sendClipboard()
    }

    /// Suspends the guest as closing a lid would, the Mac staying awake,
    /// and leaves for macOS. Coming back to Linux wakes it.
    func suspendGuest() {
        guard vm?.isRunning == true, agentUp, !stopping, !restarting,
              library?.model.setup == nil, sleep.pause() else { return }
        NSLog("Underlay: suspending Linux")
        control?.send(Proto.sleep())
    }

    /// Shuts the guest down and starts it again, with the settings as they
    /// are now.
    func restartGuest() {
        guard vm?.isRunning == true, !restarting, !stopping else { return }
        NSLog("Underlay: restarting the guest")
        CameraSharing.shared.detach()
        restarting = true
        Gamepads.shared.focusChanged()
        sleep.resume()
        hideEscape()
        requestPowerOff()
        if (away || parked), library?.model.setup == nil { goToLinux() }
    }

    // MARK: The keys, over the guest

    /// Every change of the modifiers, from the key tap or AppKit: the list
    /// shows once all three have been held a moment with no key.
    func modifiers(_ flags: NSEvent.ModifierFlags) {
        let held = flags.isSuperset(of: [.control, .option, .command])
        if held, escapeTimer == nil, escape == nil, guestVisible, askingSystem == 0, NSApp.isActive {
            escapeTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
                self?.escapeTimer = nil
                self?.showEscape()
            }
        } else if !held {
            hideEscape()
        }
    }

    func showEscape() {
        guard escape == nil, let w = (NSApp.keyWindow as? ScreenWindow) ?? windows.values.first else { return }
        escape = EscapeOverlay(over: w, stopping: stopping)
    }

    func hideEscape() {
        escapeTimer?.invalidate()
        escapeTimer = nil
        escape?.close()
        escape = nil
    }
}

/// The app's keys, shown over a guest window. It takes no clicks and no
/// keys: the chords work as they always do.
final class EscapeOverlay {
    private let panel: NSPanel

    init(over window: NSWindow, stopping: Bool) {
        let host = NSHostingView(rootView: EscapeView(stopping: stopping, compact: window.frame.width < 660,
                                                      mode: .presentation(windowed: window.styleMask.contains(.titled))))
        let size = host.fittingSize
        let f = window.frame
        panel = NSPanel(contentRect: NSRect(x: f.midX - size.width / 2, y: f.midY - size.height / 2,
                                            width: size.width, height: size.height),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.appearance = window.appearance
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: window.level.rawValue + 1)
        panel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .stationary, .moveToActiveSpace]
        panel.contentView = host
        panel.orderFront(nil)
    }

    var windowNumber: Int { panel.windowNumber }

    func close() { panel.orderOut(nil) }
}

/// The modifiers are already held. Settings has the full shortcut list.
private struct EscapeView: View {
    let stopping: Bool
    let compact: Bool
    let mode: GuestAction

    private func item(_ shortcut: GuestShortcut, _ symbol: String, _ label: String? = nil) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 20)).frame(height: 24)
            Text(label ?? shortcut.title)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1).minimumScaleFactor(0.85)
            Keys(keys: [shortcut.rawValue])
        }
        .foregroundStyle(stopping && shortcut == .power ? Theme.red : Theme.text)
        .frame(width: compact ? 80 : 100)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let force = compact ? "Force Off" : "Force Power Off"
        VStack(spacing: 14) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(compact ? 80 : 100), spacing: 0),
                                     count: compact ? 3 : 6), spacing: 14) {
                item(.switchSystem, "macwindow", compact ? "Mac" : "Switch to Mac")
                item(.window, mode.symbol, mode == .enterFullScreen ? "Full Screen" : "Window")
                item(.settings, "gearshape", "Settings")
                item(.suspend, "pause")
                item(.restart, "arrow.clockwise")
                item(.power, "power", stopping ? force : (compact ? "Off & Quit" : nil))
            }
            .frame(width: compact ? 240 : 600)
            if stopping {
                Text("Press Q again to force power off. Unsaved work will be lost.")
                    .font(.system(size: 12)).foregroundStyle(Theme.text)
            }
        }
        .padding(.horizontal, compact ? 8 : 16).padding(.vertical, 18)
        .background(.regularMaterial, in: shape)
        .overlay(shape.strokeBorder(.primary.opacity(0.12)))
        .padding(12)
    }
}
