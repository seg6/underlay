// Underlay: runs underlayd and is the guest's screen, keyboard and pointer.
//
//   Underlay                       from the app bundle: the library, which
//                                  starts a Linux (Library.swift)
//   Underlay --start               from the bundle: straight into the Linux
//                                  last chosen
//   Underlay --new                 from the bundle: the library, asking for
//                                  a new Linux
//   Underlay --underlayd PATH -- [underlayd arguments...]
//   Underlay --pack-image DISK OUT    pack a disk image for the bundle
//   Underlay --build-image DISK       from the bundle: make a new machine's
//                                     disk as the first run would, saying
//                                     how far it is on standard output
//
// Displays, the control socket and the display channel are added to
// underlayd's arguments here. Ctrl+Option+Command+Q stops the guest.
import AppKit
import Carbon.HIToolbox

struct Options {
    var underlayd = ""
    var passthrough: [String] = []
    var windowed = false
    /// Show the library in a development run, which has no machines of
    /// its own: the window as a new install shows it.
    var onboarding = false
    /// From the bundle: start the current machine at once, or ask for a
    /// new one.
    var start = false
    var newLinux = false
    var newDistro: Distro?
    var newImage: URL?
    /// Start behind the other apps, for a development run that should not
    /// take the screen.
    var background = false
    /// Run from the bundle: disk, network and settings are the app's own.
    var bundled = false
    /// Write pictures of the app's own windows here and exit (Snapshots.swift).
    var snapshots: String?

    static func parse(_ args: [String]) -> Options {
        var o = Options()
        if args.count == 1, Bundled.isBundle {
            o.bundled = true
            o.underlayd = Bundled.underlayd.path
            return o
        }
        var it = args.dropFirst().makeIterator()
        while let a = it.next() {
            switch a {
            case "--underlayd": o.underlayd = it.next() ?? ""
            case "--windowed": o.windowed = true
            case "--onboarding": o.onboarding = true
            case "--background": o.background = true
            case "--start": o.start = true
            case "--new": o.newLinux = true
            case "--new-distro":
                o.newLinux = true
                o.newDistro = it.next().flatMap(Distro.init(rawValue:))
            case "--new-image":
                o.newLinux = true
                o.newImage = it.next().map { URL(fileURLWithPath: $0) }
            case "--ui-snapshots": o.snapshots = it.next()
            case "--pack-image":
                guard let src = it.next(), let dst = it.next() else { break }
                do {
                    try ImagePack.pack(URL(fileURLWithPath: src), to: URL(fileURLWithPath: dst))
                    exit(0)
                } catch {
                    FileHandle.standardError.write("pack-image: \(error.localizedDescription)\n".data(using: .utf8)!)
                    exit(1)
                }
            case "--build-image":
                guard let dst = it.next() else { break }
                do {
                    var shown = ""
                    let found = try ImageBuild.make(URL(fileURLWithPath: dst)) { fraction, status in
                        let line = "\(Int(fraction * 100))% \(status)"
                        if line != shown { shown = line; print(line); fflush(stdout) }
                    }
                    try found.write(to: URL(fileURLWithPath: dst + ".conf"))
                    exit(0)
                } catch {
                    FileHandle.standardError.write("build-image: \(error.localizedDescription)\n".data(using: .utf8)!)
                    exit(1)
                }
            case "--": while let r = it.next() { o.passthrough.append(r) }
            default:
                FileHandle.standardError.write("unknown argument \(a)\n".data(using: .utf8)!)
                exit(2)
            }
        }
        if o.snapshots != nil { return o }
        // The bundle in a window, for trying it beside whatever else is
        // on the screen.
        if o.underlayd.isEmpty, o.passthrough.isEmpty, Bundled.isBundle {
            o.bundled = true
            o.underlayd = Bundled.underlayd.path
            return o
        }
        if o.underlayd.isEmpty {
            FileHandle.standardError.write("usage: Underlay --underlayd PATH [--windowed] -- [underlayd arguments]\n".data(using: .utf8)!)
            exit(2)
        }
        return o
    }
}

final class App: NSObject, NSApplicationDelegate {
    private(set) var options: Options
    private var changingPresentation = false
    private var pendingScreenChange = false
    var windows: [Int: ScreenWindow] = [:]
    var pacers: [Int: Pacer] = [:]
    var modes: [Int: ScreenMode] = [:]
    var vm: Process?
    var network: Process?
    var stopping = false
    var accessWatch: Timer?
    var keyTap: KeyTap?
    /// The Mac's battery, for the guest's.
    lazy var power = PowerSource { [weak self] s in self?.control?.send(Proto.power(s)) }
    lazy var prefs = MacPrefs { [weak self] p in self?.control?.send(p) }
    let sleep = SleepWatch()
    var synthetic: SyntheticTouch?
    var control: Control!
    lazy var clipboard = Clipboard(isolated: options.background && remote != nil)
    /// The trackpad's surface, which the guest's touchpad is made to match.
    let trackpadSize = TrackpadSurface.size()
    lazy var capture: PointerCapture = {
        let trackpad = trackpadSize.map { size in
            TrackpadInput(size: size) { [weak self] in self?.sendInput(Proto.touchpad, $0) }
        }
        let mouse = MouseInput { [weak self] in self?.sendInput(Proto.mouse, $0) }
        let capture = PointerCapture(trackpad: trackpad, mouse: mouse)
        capture.motionScale = { [weak self] in self?.pointerMotionScale() ?? CGSize(width: 1, height: 1) }
        return capture
    }()
    var display: DisplayChannel!
    var frames = 0
    let framesLock = NSLock()
    lazy var awake = Awake(
        frames: { [unowned self] in framesLock.lock(); defer { framesLock.unlock() }; return frames },
        inFront: { [weak self] in NSApp.isActive && self?.guestVisible == true })
    /// The app's own interface (Interface.swift).
    var statusItem: NSStatusItem?
    var remote: Remote?
    var hotKey: HotKey?
    var library: LibraryWindow?
    /// launch() ran: this run of the app has, or had, its guest.
    var launched = false
    // Keep the app alive until a worker that may have started gvproxy
    // has handed back its process, even if Quit arrived before launch.
    private var preparingBoot = false
    var platformBoot: PlatformBoot?
    var platformCheck: Timer?
    var platformProbe: Process?
    /// The guest's agent has spoken on this boot.
    var agentUp = false
    /// Quit was asked for: the guest's end is the app's.
    var quitting = false
    /// Where the `underlay` command finds the running guest.
    var execSocket: URL?
    var firstBootWatch: Timer?
    var edgeBar: EdgeBar?
    var edgePush = EdgePush()
    var escape: EscapeOverlay?
    var escapeTimer: Timer?
    /// The display on each scanout that has a window.
    var slotDisplay: [Int: String] = [:]
    /// A connected display is macOS's while others are Linux's.
    var mixed = false
    /// The app of macOS's that was last the active one.
    var lastOther: NSRunningApplication?
    var flipKey: HotKey?
    /// The guest's screens are put away for the settings window.
    var away = false
    /// Nested alerts share one input suspension.
    var askingSystem = 0
    var settingsFromLinux = false
    // Closing a guest window or suspending hides the desktop independently
    // of whether the library is open. App activation alone must not undo it.
    var desktopReturn = DesktopReturn()
    var desktopHistory = DesktopHistory()
    var parked = false
    private var sessionActive = true
    private var hostSleeping = false
    var guestVisible: Bool { !away && !parked && !sleep.paused }
    /// The guest is shutting down to be started again.
    var restarting = false
    /// Two fingers or more are on the trackpad (see `scrolling`).
    var fingersScrolling = false
    /// Open the app again once it has ended, with these arguments: another
    /// machine was chosen, or the guest ended with the library showing.
    var openAgain = false
    var openArguments: [String] = []
    var bootedAt = Date()
    var bootedWith: MachineSettings?
    /// The mode Linux gets on a display: below its notch when that display
    /// was chosen so as Linux started, and only in full screen.
    private func guestMode(for d: ConnectedDisplay) -> ScreenMode {
        Screens.mode(d.screen, hideNotch: !options.windowed && bootedWith?.hiddenNotches.contains(d.id) == true)
    }
    var usr1: DispatchSourceSignal?
    var usr2: DispatchSourceSignal?
    var term: DispatchSourceSignal?

    init(options: Options) { self.options = options }

    func applicationWillFinishLaunching(_ note: Notification) {
        if options.bundled, !options.background { Notices.shared.start() }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        remote = Remote(app: self)
        if let dir = options.snapshots { return Snapshots.run(to: URL(fileURLWithPath: dir)) }
        // A development run with a guest named on the command line goes
        // straight to it; the bundle opens on the library.
        guard options.bundled || options.onboarding else { return startLinux() }
        NSApp.setActivationPolicy(.regular)
        if options.start, UserDefaults.standard.string(forKey: "machine") != nil, Machines.current.installed {
            if Machines.current.pendingAutologin != nil {
                showLibrary()
                library?.model.start()
                return
            }
            return startLinux()
        }
        showLibrary()
        if options.newLinux { library?.model.new(options.newDistro, image: options.newImage) }
    }

    /// The account a new Linux's first boot makes, given to every boot of
    /// this run; the guest makes it once.
    var firstAccount: FirstAccount?

    /// Starts the current machine: with the screen, or behind the library
    /// (a first start, which sets itself up for minutes).
    func startLinux(behind: Bool = false) {
        guard !launched else { return goToLinux() }
        launched = true
        if behind {
            away = true
            settingsFromLinux = true
        } else {
            away = false
            library?.window.orderOut(nil)
        }
        launch()
        if behind {
            installMainMenu(true)
            watchFirstBoot()
        }
    }

    func launch() {
        installMainMenu(false)
        setupStatusItem()
        InputTranslator.onModifiers = { [weak self] in self?.modifiers($0) }
        if !options.background {
            hotKey = HotKey { [weak self] in
                guard let self else { return }
                if let practice = library?.model.practice, practice.active {
                    practice.state.update(ShortcutPractice.modifiers, key: UInt16(kVK_ANSI_H))
                    return
                }
                switchDesktop()
            }
            flipKey = HotKey(key: kVK_ANSI_D, id: 2) { [weak self] in
                guard self?.library?.model.practice?.active != true else { return }
                self?.flipDisplayUnderPointer()
            }
        }
        lastOther = NSWorkspace.shared.frontmostApplication.flatMap { $0 == .current ? nil : $0 }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if let app, app != .current { self?.lastOther = app }
        }
        do {
            display = try DisplayChannel()
        } catch {
            fail("\(error.localizedDescription)")
        }
        display.onFrame = { [weak self] _, _, _, _ in
            guard let self else { return }
            framesLock.lock(); frames += 1; framesLock.unlock()
        }
        display.onCursor = { [weak self] scanout, cursor in
            self?.windows[Int(scanout)]?.view.setCursor(cursor)
        }
        display.start()
        boot()
        if trackpadSize != nil {
            capture.trackpad?.connect()
            synthetic = SyntheticTouch(trackpad: capture.trackpad)
        }

        NSApp.setActivationPolicy(.regular)
        if !options.windowed, !away {
            // Nothing of macOS shows while the guest is in front.
            NSApp.presentationOptions = App.guestPresentation(captured: capture.on)
        }
        if !options.background, !away { NSApp.activate() }
        syncScreens(initial: true)
        if options.background { NSApp.hide(nil) }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.syncScreens() }

        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            self?.chord(e) == true ? nil : e
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.releasePointer()
            Gamepads.shared.focusChanged()
            self?.desktopReturn.cancel()
            self?.windows.values.forEach { $0.view.input.releaseAll() }
            self?.hideEscape()
            self?.hideEdgeBar()
            if self?.guestVisible == true { self?.clipboard.leaving() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Touch.shared.refreshEnrollment()
            self?.cameBack()
            Gamepads.shared.focusChanged()
        }
        // A sheet or alert keeps the app active but needs the Mac
        // pointer. Let a switch between two scanouts settle first.
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                                               object: nil, queue: .main) { [weak self] note in
            guard note.object is ScreenWindow else { return }
            Gamepads.shared.focusChanged()
            DispatchQueue.main.async {
                if !(NSApp.keyWindow is ScreenWindow) { self?.releasePointer() }
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                               object: nil, queue: .main) { [weak self] note in
            if note.object is ScreenWindow { self?.takePointer() }
            Gamepads.shared.focusChanged()
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                               object: nil, queue: .main) { [weak self] note in
            guard note.object is ScreenWindow else { return }
            self?.recordDesktop(.visibility)
            self?.reconcileInput()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            self?.recordDesktop(.space)
            self?.reconcileInput()
        }
        // The guest's counter stopped while the Mac slept; its agent sets
        // the clock again.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            self?.recordDesktop(.wake)
            self?.hostSleeping = false
            self?.sleep.macWoke()
            Gamepads.shared.sleeping = false
            CameraSharing.shared.sleeping = false
            self?.releasePointer()
            self?.capture.trackpad?.connect()
            self?.keyTap?.refresh()
            if let self {
                self.syncScreens()
                self.windows.keys.forEach(self.reattachLinks)
                self.takePointer()
            }
            self?.windows.values.forEach { $0.view.input.releaseAll() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            self?.sessionActive = false
            Gamepads.shared.sessionActive = false
            CameraSharing.shared.sessionActive = false
            self?.windows.values.forEach { $0.view.input.releaseAll() }
            self?.releasePointer()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            self?.sessionActive = true
            Gamepads.shared.sessionActive = true
            CameraSharing.shared.sessionActive = true
            self?.takePointer()
        }
        sleep.onWillSleep = { [weak self] in
            self?.desktopReturn.cancel()
            self?.recordDesktop(.sleep)
            self?.hostSleeping = true
            Gamepads.shared.sleeping = true
            CameraSharing.shared.sleeping = true
            self?.windows.values.forEach { $0.view.input.releaseAll() }
            self?.releasePointer()
            guard let self, self.agentUp, !self.stopping, !self.restarting else { return false }
            self.control?.send(Proto.sleep())
            return true
        }
        sleep.onPause = { [weak self] in
            self?.recordDesktop(.suspend)
            self?.parkGuest()
        }
        sleep.onWake = { [weak self] in
            NSLog("Underlay: waking Linux")
            self?.control?.send(Proto.wake())
        }
        sleep.start()
        power.start()
        prefs.start()
        Focus.shared.has = { [weak self] in NSApp.isActive && self?.guestVisible == true }
        Gamepads.shared.hasFocus = { [weak self] in
            guard let self, !self.options.background, !self.stopping, !self.restarting else { return false }
            return self.inputWindow != nil
        }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in Focus.shared.check() }
        awake.start()
        if !options.background { startKeyTap() }
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { [weak self] in self?.stop() }
        term.resume()
        self.term = term
        signal(SIGUSR1, SIG_IGN)
        let usr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        usr1.setEventHandler { [weak self] in
            guard let self else { return }
            framesLock.lock(); let n = frames; framesLock.unlock()
            NSLog("Underlay: %d frames shown", n)
            if let dir = ProcessInfo.processInfo.environment["UNDERLAY_SNAPSHOT_DIR"] {
                display.snapshot(to: URL(fileURLWithPath: dir))
            }
        }
        usr1.resume()
        self.usr1 = usr1
        signal(SIGUSR2, SIG_IGN)
        let usr2 = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        usr2.setEventHandler { [weak self] in self?.toggleTrace() }
        usr2.resume()
        self.usr2 = usr2
    }

    private var traceToggled = Date.distantPast

    /// Starts a frame trace, or ends it and writes it (FrameTrace.swift).
    /// A sound marks each, as nothing on screen may change.
    func toggleTrace() {
        // A held chord repeats; one press is one toggle.
        let now = Date()
        guard now.timeIntervalSince(traceToggled) > 1 else { return }
        traceToggled = now
        display.trace.toggle(views: windows.mapValues { $0.view })
        NSSound(named: display.trace.isOn ? "Tink" : "Pop")?.play()
    }

    /// Starts the guest: a control socket of its own for each boot, the
    /// displays as they are now, and in the bundle the disk and network.
    func boot(afterNetwork previousNetwork: Process? = nil) {
        display.newBoot()
        do {
            control = try Control()
        } catch {
            fail("\(error.localizedDescription)")
        }
        bootedAt = Date()
        bootedWith = MachineSettings()
        library?.model.settings?.booted = bootedWith
        agentUp = false
        _ = Media.shared

        // Launching is asking for Linux: it has a display to come up on.
        if !options.windowed { giveLinuxADisplay() }
        let screens = Screens.current()
        var args: [String] = []
        for slot in 0..<Screens.count {
            let fallback = slot == Screens.builtIn ? Screens.builtInFallback : Screens.externalFallback
            let mode = screens[slot].map(guestMode) ?? fallback
            if let screen = screens[slot]?.screen, modes[slot]?.topInset != mode.topInset {
                windows[slot]?.cover(screen, topInset: mode.topInset)
            }
            modes[slot] = mode
            args += ["--display", mode.arg + (screens[slot] == nil ? ",off" : "")]
        }
        if let t = trackpadSize { args += ["--touchpad", "\(t.width)x\(t.height)"] }
        let vmArgs = args + ["--control", control.path, "--display-service", display.name]
        if options.bundled {
            preparingBoot = true
            let bootControl = control!
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                do {
                    for disk in Machines.current.attachedDisks where disk.exists {
                        do { _ = try disk.checkedSize() }
                        catch { throw DiskError("Couldn’t attach \(disk.url.lastPathComponent). \(error.localizedDescription)") }
                    }
                    try Bundled.prepareDisk()
                    if let previousNetwork {
                        for _ in 0..<400 where previousNetwork.isRunning { usleep(100_000) }
                        guard !previousNetwork.isRunning else {
                            throw NSError(domain: "Underlay", code: 1, userInfo: [
                                NSLocalizedDescriptionKey: "The previous network helper did not stop."
                            ])
                        }
                    }
                    let boot = try PlatformBoot(folder: Machines.current.folder,
                                                cache: Bundled.support.appendingPathComponent("platforms"),
                                                resources: Bundled.contents.appendingPathComponent("Resources"))
                    try Bundled.grow(boot.disk)
                    let net: Process?, sock: URL, bridge: String?
                    let nativeBridge = Machines.current.nativeBridgeInterface
                    if let nic = nativeBridge {
                        (net, sock) = try Bundled.startBridge(nic)
                        bridge = sock.path
                    } else if let nic = Machines.current.bridgeInterface {
                        guard let path = LAN.available[nic] else {
                            throw NSError(domain: "Underlay", code: 1, userInfo: [
                                NSLocalizedDescriptionKey: "The bridge for \(nic) is unavailable. Select the shared network in Resources."
                            ])
                        }
                        (net, sock, bridge) = (nil, try Bundled.networkPath(), path)
                    } else {
                        (net, sock) = try Bundled.startNetwork()
                        bridge = nil
                    }
                    DispatchQueue.main.async { [self] in
                        guard control === bootControl else {
                            if let net, net.isRunning { net.terminate() }
                            return
                        }
                        preparingBoot = false
                        execSocket = sock.deletingLastPathComponent().appendingPathComponent("exec.sock")
                        if let net { watchNetwork(net, bridgeInterface: nativeBridge) }
                        bootedWith?.shares = Machines.current.shares
                        platformBoot = boot
                        startVM(Bundled.underlaydArguments(net: sock, bridge: bridge, boot: boot) + vmArgs)
                    }
                } catch {
                    DispatchQueue.main.async { [self] in
                        guard control === bootControl else { return }
                        preparingBoot = false
                        startupFailed(error)
                    }
                }
            }
        } else {
            startVM(options.passthrough + vmArgs)
        }
    }

    private func startupFailed(_ error: Error) {
        if let boot = platformBoot, boot.trial, vm?.isRunning != true {
            do { try boot.cancel() } catch { NSLog("Underlay: recovery deferred: %@", error.localizedDescription) }
        }
        platformBoot = nil
        DiskLock.shared.begin(nil)
        if stopping { return vmGone() }
        guard options.bundled, !options.background else { fail(error.localizedDescription) }
        NSApp.presentationOptions = []
        NSApp.activate()
        Ask.failed("Couldn’t start \(Machines.current.name)", error)
        openAgain = !quitting
        vmGone()
    }

    func connectShares() {
        guard options.bundled, let settings = library?.model.settings, settings.liveShares == nil,
              let bootedWith, vm?.isRunning == true, !stopping, !restarting else { return }
        let live = LiveShares(bootedWith.shares)
        LiveShares.current = live
        settings.liveShares = live
        live.changed = { [weak self, weak settings, weak live] in
            guard let live, LiveShares.current === live else { return }
            self?.bootedWith?.shares = live.effective
            settings?.booted = self?.bootedWith
        }
        live.update(settings.shares)
    }

    private func connectControl(to pid: pid_t) {
        // underlayd's exit, not the socket closing, ends or restarts a boot.
        let bootControl = control!
        clipboard.newBoot(bootControl)
        Bridge.current = bootControl
        bootControl.serve(peer: pid, onOpen: { [weak self] in
            guard Bridge.current === bootControl, self?.stopping == false, self?.restarting == false else { return }
            self?.agentUp = true
            self?.sendNotches()
            self?.power.resend()
            self?.prefs.resend()
            if let a = self?.firstAccount { self?.control.send(Proto.account(a)) }
            Stutter.newBoot()
            if NSApp.isActive { self?.sendClipboard() }
        }, onFrame: { [weak self, clipboard] kind, payload in
            if kind == Proto.Kind.clip.rawValue { clipboard.feed(payload, from: bootControl) }
            if kind == Proto.Kind.suspended.rawValue {
                DispatchQueue.main.async {
                    guard let self, Bridge.current === bootControl, !self.stopping, !self.restarting else { return }
                    self.sleep.guestSuspended()
                }
            }
            if kind == Proto.Kind.stats.rawValue { Stutter.stats(payload) }
            if kind == Proto.Kind.bridge.rawValue { Bridge.receive(payload, from: bootControl) }
        }) {}
        Bridge.send = { [weak bootControl] data in bootControl?.send(data) }
        connectShares()
    }

    private func finishBoot() {
        platformCheck?.invalidate()
        platformCheck = nil
        if let probe = platformProbe, probe.isRunning { probe.terminate() }
        platformProbe = nil
        desktopReturn.cancel()
        sleep.reset()
        firstBootWatch?.invalidate()
        firstBootWatch = nil
        Bridge.setupReply = nil
        clipboard.newBoot(nil)
        LiveShares.current = nil
        library?.model.settings?.liveShares = nil
        Bridge.current = nil
        Gamepads.shared.end()
        control?.invalidate()
        execSocket = nil
        agentUp = false
        CameraSharing.shared.detach()
        DiskLock.shared.begin(nil)
    }

    func startVM(_ arguments: [String]) {
        guard !stopping else { vmGone(); return }
        if let i = arguments.firstIndex(of: "--shader-log"), i + 1 < arguments.count {
            Stutter.shaderLog = URL(fileURLWithPath: arguments[i + 1])
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: options.underlayd)
        p.arguments = arguments
        p.terminationHandler = { [weak self] proc in
            NSLog("Underlay: underlayd exited with %d", proc.terminationStatus)
            DispatchQueue.main.async {
                guard let self, self.vm === proc else { return }
                self.finishBoot()
                self.vm = nil
                let boot = self.platformBoot
                self.platformBoot = nil
                if let boot, boot.trial {
                    do { try boot.cancel() } catch { return self.startupFailed(error) }
                    if !self.stopping && !self.restarting {
                        if boot.state.active != nil && boot.state.recheck != true {
                            NSLog("Underlay: Linux update failed, returning to the saved platform")
                            return self.reboot()
                        }
                        return self.startupFailed(PlatformFailure("Linux did not confirm the update. The original disk is unchanged. The attempted boot is in Snapshots. Retry or open the original disk with its previous Underlay version."))
                    }
                }
                if self.restarting, !self.stopping {
                    self.restarting = false
                    self.reboot()
                } else if proc.terminationReason == .exit, proc.terminationStatus == Proto.resetExitCode,
                   !self.stopping {
                    self.reboot()
                } else if proc.terminationReason == .exit, proc.terminationStatus == Proto.diskInUseExitCode {
                    self.diskInUse()
                } else if !self.stopping, proc.terminationReason != .exit || proc.terminationStatus != 0 {
                    self.vmFailed(proc)
                } else {
                    // A normal shutdown inside Linux returns to the library.
                    if !self.stopping, self.options.bundled { self.openAgain = true }
                    self.vmGone()
                }
            }
        }
        if options.bundled {
            // What underlayd says goes beside the guest's console, for the
            // window shown when it stops by itself.
            let log = Bundled.underlaydLog
            try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: log.path, contents: nil)
            p.standardError = try? FileHandle(forWritingTo: log)
        }
        do { try p.run() } catch { return startupFailed(error) }
        vm = p
        Bundled.usbProcess = options.bundled ? p : nil
        connectControl(to: p.processIdentifier)
        DiskLock.shared.begin(options.bundled && Machines.current.encryptedVolume != nil ? p : nil)
        if let boot = platformBoot, boot.trial { monitorPlatform(boot, vm: p) }
        if options.bundled, let index = arguments.firstIndex(of: "--webcam"), arguments.indices.contains(index + 1) {
            CameraSharing.shared.attach(machine: Machines.current, endpoint: WebcamEndpoint(path: arguments[index + 1], process: p))
        }
    }

    var canChangePresentation: Bool {
        launched && !options.background && guestVisible && !stopping && !restarting &&
            !changingPresentation && askingSystem == 0 && !windows.isEmpty && NSApp.modalWindow == nil &&
            library?.window.attachedSheet == nil && !windows.values.contains { $0.attachedSheet != nil }
    }

    /// Change the Mac windows only. No display disconnects, no replacement
    /// scanouts, and no VM restart. Leave the key tap before altering windows.
    @objc func toggleGuestPresentation() {
        guard canChangePresentation else { return }
        let wasWindowed = options.windowed
        DispatchQueue.main.async { [weak self] in
            guard let self, self.canChangePresentation, self.options.windowed == wasWindowed else { return }
            self.changePresentation()
        }
    }

    func changePresentation(recovering: Bool = false) {
        if !recovering { desktopReturn.cancel() }
        let screens = Screens.current()
        guard screens.count == windows.count,
              windows.allSatisfy({ screens[$0.key]?.id == slotDisplay[$0.key] }),
              let focus = (NSApp.keyWindow as? ScreenWindow) ?? cursorWindow() ?? windows.values.first
        else { syncScreens(); return }

        changingPresentation = true
        hideEscape()
        hideEdgeBar()
        releasePointer()
        if library?.isVisible == true { library?.window.close() }
        options.windowed.toggle()
        NSApp.presentationOptions = options.windowed ? [] : App.guestPresentation(captured: capture.on)
        let machine = options.bundled ? Machines.current : nil
        var changes: [Proto.DisplayState] = []
        for (slot, window) in windows {
            guard let shown = screens[slot] else { continue }
            let screen = shown.screen
            let mode = guestMode(for: shown)
            window.setCovering(!options.windowed, on: screen, machine: machine, topInset: mode.topInset) { [weak self] in
                self?.performGuestAction($0)
            }
            if modes[slot] != mode {
                changes.append(state(slot, mode, on: true))
                modes[slot] = mode
            }
            reattachLinks(slot)
        }
        if !changes.isEmpty { control.send(Proto.displays(changes)) }
        sendNotches()
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        if options.windowed {
            windows.values.forEach { $0.orderFront(nil) }
            if recovering { focus.recoverOnCurrentSpace() } else { focus.makeKeyAndOrderFront(nil) }
        } else {
            GuestSpace.restore(Array(windows.values), focus: focus)
        }
        changingPresentation = false
        if pendingScreenChange {
            pendingScreenChange = false
            syncScreens()
        }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        takeInput()
        if !options.windowed { verifyReturn() }
        Gamepads.shared.focusChanged()
    }

    /// Tells the guest, through its agent, which part of each scanout the
    /// notch hides. A titled window shows no notch.
    func sendNotches() {
        let screens = Screens.current()
        for slot in 0..<Screens.count {
            // A display cropped below its notch has none to keep clear.
            let cropped = screens[slot].map { guestMode(for: $0).topInset > 0 } ?? false
            let n = options.windowed || cropped ? nil : (screens[slot]?.screen).flatMap(Screens.notch)
            control.send(Proto.notch(scanout: UInt32(slot), x: UInt32(n?.x ?? 0), y: 0,
                                     width: UInt32(n?.width ?? 0), height: UInt32(n?.height ?? 0)))
            if let n { NSLog("Underlay: scanout %d notch %dx%d at %d", slot, n.width, n.height, n.x) }
        }
    }

    /// Gives every present screen a window and tells the guest which
    /// scanouts have a display, at what mode.
    func syncScreens(initial: Bool = false) {
        // AppKit can report a workspace change synchronously when the
        // Dock returns. Reconcile only after every window has its new style.
        if changingPresentation { pendingScreenChange = true; return }
        let displays = Screens.connected()
        var screens: [Int: ConnectedDisplay] = [:]
        for d in displays { if let slot = d.slot { screens[slot] = d } }
        var changes: [Proto.DisplayState] = []
        mixed = displays.contains { $0.owner == .mac }
        for slot in 0..<Screens.count {
            if let shown = screens[slot] {
                let screen = shown.screen
                let mode = guestMode(for: shown)
                // By the display's identity: a window that is hidden with
                // the app has no screen to compare.
                if windows[slot] != nil, slotDisplay[slot] != shown.id {
                    close(slot)
                }
                if windows[slot] == nil {
                    open(slot, on: screen, topInset: mode.topInset)
                    if !initial || modes[slot] != mode {
                        changes.append(state(slot, mode, on: true))
                    }
                } else if modes[slot] != mode {
                    windows[slot]!.cover(screen, topInset: mode.topInset)
                    changes.append(state(slot, mode, on: true))
                } else if !options.windowed, windows[slot]!.frame != screen.frame {
                    // The same display at another place in the arrangement.
                    windows[slot]!.cover(screen, topInset: mode.topInset)
                }
                slotDisplay[slot] = shown.id
                modes[slot] = mode
                NSLog("Underlay: scanout %d on %@ at %@", slot, screen.localizedName, mode.arg)
            } else if windows[slot] != nil {
                close(slot)
                slotDisplay[slot] = nil
                changes.append(state(slot, modes[slot]!, on: false))
                NSLog("Underlay: scanout %d disconnected", slot)
            }
        }
        if !changes.isEmpty {
            control.send(Proto.displays(changes))
            sendNotches()
        }
        guard guestVisible else {
            // Screens that came while the settings show wait with the rest.
            windows.values.forEach { $0.orderOut(nil) }
            return
        }
        if windows.isEmpty, !options.windowed, !initial, !NSApp.isHidden {
            // Linux's last display went to macOS, or was unplugged with
            // only macOS's left: that is being on macOS.
            releasePointer()
            NSApp.hide(nil)
            return
        }
        // With the pointer on a display of macOS's, a change of screens
        // does not bring it over.
        if mixed, !NSApp.isActive, !initial { return }
        takeInput()
    }

    /// Makes sure Linux has a display to show on: with every connected one
    /// given to macOS, the one the pointer is on becomes Linux's. Asking for
    /// Linux is the only thing that does this.
    func giveLinuxADisplay() {
        let displays = Screens.connected()
        guard !displays.isEmpty, !displays.contains(where: { $0.owner == .linux }) else { return }
        let here = Screens.display(at: NSEvent.mouseLocation) ?? displays[0]
        NSLog("Underlay: every display was macOS's; %@ is Linux's now", here.name)
        Screens.setOwner(.linux, of: here.id)
    }

    /// Gives the display to the other system and has the guest see it come
    /// or go.
    func setOwner(_ owner: Owner, of display: String) {
        Screens.setOwner(owner, of: display)
        let had = capture.on
        // The Mac's cursor may be parked on the display that is leaving.
        if had { releasePointer() }
        syncScreens()
        if had, !windows.isEmpty, NSApp.isActive, !NSApp.isHidden { takePointer() }
    }

    /// Ctrl-Opt-Cmd-D: the display the pointer is on goes to the other
    /// system. In Linux that is the display the guest's cursor is on.
    func flipDisplayUnderPointer() {
        // With one display there is nothing to give: H is the way to macOS.
        guard !options.windowed, guestVisible, !NSApp.isHidden, NSScreen.screens.count > 1 else { return }
        if NSApp.isActive, capture.on {
            let latest = cursorWindow().flatMap { w in windows.first { $0.value === w }?.key }
            guard let slot = latest ?? windows.keys.first, let id = slotDisplay[slot] else { return }
            setOwner(.mac, of: id)
        } else if let d = Screens.display(at: NSEvent.mouseLocation) {
            setOwner(d.owner.other, of: d.id)
            if d.owner == .mac, let w = windows.values.first(where: { $0.screen == d.screen }) {
                // It is Linux's now and the pointer is on it.
                enterFromMac(w)
            }
        }
    }

    // MARK: Linux and macOS side by side

    /// How hard the pointer has been pushed against the edge of a display of
    /// Linux's that has one of macOS's beyond it.
    private var edgePressure: CGFloat = 0

    /// Pointer motion while the guest has the pointer. The guest's cursor
    /// stops at the edge of its outputs; pushed on against an edge with a
    /// display of macOS's behind it, the pointer goes over to macOS there.
    func pointerMoved(dx: CGFloat, dy: CGFloat, dragging: Bool) {
        Touch.shared.presence()
        guard capture.on, !options.windowed else { return }
        // A drag belongs to Linux through button-up, even at a boundary
        // with a Mac display. Releasing capture would release the button.
        if dragging {
            edgePush = EdgePush()
            edgePressure = 0
            return
        }
        if pushedAtTop(dx: dx, dy: dy) { return }
        guard mixed else { return }
        guard let sample = guestPointer() else { return }
        let w = sample.window, hot = sample.point
        let picture = w.view.tiles.rect(in: w.view.bounds)
        // The view's y grows upwards; an event's dy grows downwards.
        var out = CGVector.zero
        if hot.x <= picture.minX + 3, dx < 0 { out.dx = -1 }
        if hot.x >= picture.maxX - 3, dx > 0 { out.dx = 1 }
        if hot.y >= picture.maxY - 3, dy < 0 { out.dy = 1 }
        if hot.y <= picture.minY + 3, dy > 0 { out.dy = -1 }
        guard out != .zero else {
            edgePressure = 0
            return
        }
        edgePressure += (out.dx != 0 ? abs(dx) : 0) + (out.dy != 0 ? abs(dy) : 0)
        // A deliberate push, not a pointer that came to rest at the edge.
        guard edgePressure > 24 else { return }
        let at = w.convertPoint(toScreen: w.view.convert(hot, to: nil))
        let beyond = out.dy > 0 ? Screens.beyondTop(of: w.frame, x: at.x + out.dx * 3)
            : NSPoint(x: at.x + out.dx * 3, y: at.y + out.dy * 3)
        guard let there = Screens.display(at: beyond), there.owner == .mac else { return }
        edgePressure = 0
        NSLog("Underlay: the pointer goes over to macOS on %@", there.name)
        releasePointer(at: globalPoint(beyond))
        // The keys follow: the app that had them before this one has them
        // again. Only stepping down leaves this app the active one.
        let other = lastOther.flatMap { $0.isTerminated ? nil : $0 }
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
        if other?.activate() != true { NSApp.deactivate() }
    }

    /// The Mac's pointer came onto a display of Linux's while macOS had it:
    /// Linux takes it there, and the keys with it.
    func enterFromMac(_ w: ScreenWindow) {
        guard mixed, !options.windowed, guestVisible, !NSApp.isHidden, !NSApp.isActive, !capture.on,
              askingSystem == 0, vm?.isRunning == true else { return }
        NSLog("Underlay: the pointer comes over to Linux")
        // Activation takes the pointer and places it from the same path as a desktop toggle.
        w.makeKey()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// What shows is what gets the keys: while the guest's screens cover
    /// the Mac's, the app is the active one and a screen of the guest's its
    /// key window, with no click to make it so. A guest that comes up while
    /// another app is in front (a long first boot) takes over as its
    /// picture does.
    func takeInput() {
        guard guestVisible, !windows.isEmpty, !NSApp.isHidden, !options.background else { return }
        // The Mac's own dialog has the keys while it is up.
        guard askingSystem == 0 else { return }
        // Not from under a window of the app's own that has them (an alert).
        if NSApp.keyWindow == nil, NSApp.modalWindow == nil {
            (windows.values.first { $0.screen == NSScreen.main } ?? windows.values.first)?.makeKeyAndOrderFront(nil)
        }
        windows.values.forEach { $0.makeFirstResponder($0.view) }
        if NSApp.isActive {
            takePointer()
        } else if !options.windowed {
            // Becoming active calls cameBack(), which takes the pointer.
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// The guest takes the pointer while Underlay is in front (not in a
    /// window, where the pointer has to be able to leave). The Mac's cursor
    /// waits at the edge of the display.
    /// Off the main thread: a picture is many frames, and the socket
    /// writes wait for the guest to take them.
    private let clipboardQueue = DispatchQueue(label: "clipboard")

    func sendClipboard() {
        let frames = clipboard.comingIn()
        guard !frames.isEmpty, let control else { return }
        clipboardQueue.async { frames.forEach(control.send) }
    }

    private var inputWindow: ScreenWindow? {
        guard guestVisible, askingSystem == 0, sessionActive, !hostSleeping, !changingPresentation,
              NSApp.isActive, !NSApp.isHidden, NSApp.modalWindow == nil,
              let window = NSApp.keyWindow as? ScreenWindow, window.attachedSheet == nil,
              window.presentedOnCurrentDesktop else { return nil }
        return window
    }

    private func reconcileInput() {
        if inputWindow == nil {
            if capture.on { windows.values.forEach { $0.view.input.releaseAll() } }
            releasePointer()
        } else {
            takePointer()
        }
        Gamepads.shared.focusChanged()
    }

    func coveringWindow(at pointer: CGPoint) -> ScreenWindow? {
        guard let slot = Screens.display(at: pointer)?.slot else { return nil }
        return windows[slot]
    }

    private var pointerLayout: PointerLayout? {
        guard let layout = Bridge.pointerLayout, layout.matches(windows.keys) else { return nil }
        return layout
    }

    /// Place the pointer before showing the old scanout, then again at
    /// capture. The Mac pointer may have moved during a Space transition.
    func placeGuestPointer(at pointer: CGPoint) {
        guard let target = coveringWindow(at: pointer) else { return }
        let view = target.view
        view.input.handoff(at: view.convert(target.convertPoint(fromScreen: pointer), from: nil),
                           in: view.tiles.rect(in: view.bounds), layout: Bridge.pointerLayout,
                           scanouts: windows.keys)
    }

    func takePointer() {
        // Not while the settings show: the pointer is macOS's then, whatever
        // else (a change of screens, the menu bar coming back) asks.
        guard !options.windowed, !options.background, !capture.on, edgeBar == nil,
              let screen = inputWindow?.screen else { return }
        let sampledAt = ProcessInfo.processInfo.systemUptime
        let pointer = NSEvent.mouseLocation
        let park = globalPoint(Screens.cursorParkingPoint(in: screen.frame))
        capture.begin(park: park == globalPoint(pointer) ? nil : park, sampledAt: sampledAt)
        guard capture.on else { return }
        NSApp.presentationOptions = App.guestPresentation(captured: true)
        placeGuestPointer(at: pointer)
        recordDesktop(.capture)
        let target = coveringWindow(at: pointer)
        for window in windows.values {
            let view = window.view
            let local = view.convert(window.convertPoint(fromScreen: pointer), from: nil)
            let anchor = window === target && (windows.count == 1 || pointerLayout != nil)
                && view.tiles.rect(in: view.bounds).contains(local)
            view.overlay.show(true, at: anchor ? local : nil)
            view.refreshCursor()
        }
        // A cursor set as the app comes to the front can be lost: set it
        // again once activation has settled.
        for delay in [0.1, 0.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.capture.on else { return }
                self.windows.values.forEach { $0.view.refreshCursor() }
            }
        }
    }

    /// Some compositors (Hyprland) do not report the cursor hotspot, so use
    /// their Wayland pointer position when it agrees with the current layout.
    private func layoutPointer() -> (window: ScreenWindow, point: CGPoint)? {
        guard let layout = pointerLayout,
              let p = Bridge.pointerPosition, let at = layout.locate(p),
              let w = windows[at.scanout] else { return nil }
        let picture = w.view.tiles.rect(in: w.view.bounds)
        guard picture.width > 0, picture.height > 0 else { return nil }
        return (w, CGPoint(x: picture.minX + at.x * picture.width,
                           y: picture.minY + (1 - at.y) * picture.height))
    }

    private func guestPointer() -> (window: ScreenWindow, point: CGPoint, moved: Date)? {
        if let p = layoutPointer() { return (p.window, p.point, Date()) }
        return windows.values.compactMap { w in
            w.view.overlay.pointerSample().map { (window: w, point: $0.point, moved: $0.moved) }
        }.max { $0.moved < $1.moved }
    }

    /// Guest logical pixels per Mac point on the output under the guest pointer.
    private func pointerMotionScale() -> CGSize {
        guard let layout = pointerLayout,
              let sample = guestPointer(),
              let slot = windows.first(where: { $0.value === sample.window })?.key,
              let rect = layout.rect(scanout: slot) else { return CGSize(width: 1, height: 1) }
        let picture = sample.window.view.tiles.rect(in: sample.window.view.bounds)
        guard picture.width > 0, picture.height > 0 else { return CGSize(width: 1, height: 1) }
        return CGSize(width: rect.width / picture.width, height: rect.height / picture.height)
    }

    func cursorWindow() -> ScreenWindow? { guestPointer()?.window }

    /// macOS takes the pointer back, its cursor where the guest's was.
    func releasePointer(at place: CGPoint? = nil) {
        guard capture.on else { return }
        edgePush = EdgePush()
        edgePressure = 0
        let point = place ?? guestPointer().map { sample in
            let w = sample.window
            return globalPoint(w.convertPoint(toScreen: w.view.convert(sample.point, to: nil)))
        }
        capture.end(at: point)
        NSApp.presentationOptions.remove(.disableProcessSwitching)
        recordDesktop(.release)
        windows.values.forEach { $0.view.overlay.show(false); $0.view.refreshCursor() }
    }

    /// AppKit's screen coordinates (origin bottom left of the first screen)
    /// to Quartz's (origin top left).
    func globalPoint(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x, y: (NSScreen.screens.first?.frame.height ?? 0) - p.y)
    }

    func state(_ slot: Int, _ m: ScreenMode, on: Bool) -> Proto.DisplayState {
        Proto.DisplayState(scanout: UInt32(slot), enabled: on, width: UInt32(m.width), height: UInt32(m.height),
                           refreshHz: UInt32(m.hz), widthMM: UInt16(m.widthMM), heightMM: UInt16(m.heightMM))
    }

    /// Every input report to the guest goes through here, so the frame trace
    /// can note when it left.
    func sendInput(_ device: UInt8, _ events: [Proto.Event]) {
        control.send(Proto.input(device, events))
        if device != Proto.keyboard { Stutter.input(at: uptimeNs(), scroll: scrolling(device, events)) }
        if display.trace.isOn { display.trace.input(device: device, sentNs: uptimeNs()) }
    }

    /// Whether a pointer report is of a scroll: a wheel's step, or the
    /// trackpad with two fingers or more on it. The guest redraws at each
    /// of those, which the frame statistics go by.
    private func scrolling(_ device: UInt8, _ events: [Proto.Event]) -> Bool {
        if device == Proto.touchpad {
            // BTN_TOOL_FINGER says one finger is down; the other tool keys
            // (DOUBLETAP 0x14d and on, QUINTTAP 0x148) say more are.
            for e in events where e.type == 1 && (e.code == 0x148 || (0x14d...0x14f).contains(e.code)) {
                fingersScrolling = e.value != 0
            }
            return fingersScrolling
        }
        // EV_REL: REL_HWHEEL 6, REL_WHEEL 8 and their high-resolution kin.
        return events.contains { $0.type == 2 && [6, 8, 11, 12].contains($0.code) }
    }

    func reattachLinks(_ slot: Int) {
        guard let view = windows[slot]?.view else { return }
        pacers[slot]?.attach(to: view)
        display.trace.attach(slot, to: view)
    }

    func open(_ slot: Int, on screen: NSScreen, topInset: CGFloat) {
        let input = InputTranslator(scanout: slot) { [weak self] device, events in
            self?.sendInput(device, events)
        }
        let win = ScreenWindow(screen: screen, input: input, capture: capture, covering: !options.windowed, topInset: topInset)
        win.onUserClose = { [weak self] in self?.parkGuest() }
        if options.windowed {
            win.installBar(on: screen, machine: options.bundled ? Machines.current : nil) { [weak self] action in
                self?.performGuestAction(action)
            }
        }
        win.view.pointerLayout = { [weak self] in self?.pointerLayout }
        win.view.onCapturedMotion = { [weak self] dx, dy, dragging in
            self?.pointerMoved(dx: dx, dy: dy, dragging: dragging)
        }
        win.view.onEntered = { [weak self, weak win] in win.map { self?.enterFromMac($0) } }
        let pacer = Pacer(scanout: UInt32(slot), view: win.view) { [weak self] in self?.control.send($0) }
        pacers[slot] = pacer
        win.view.overlay.show(capture.on)
        display.setLayer(win.view.tiles, pacer: pacer, overlay: win.view.overlay, for: UInt32(slot))
        if !options.background { pacer.trackVisibility(of: win) }
        windows[slot] = win
        win.view.onRateChange = { [weak self] in self?.reattachLinks(slot) }
        display.trace.attach(slot, to: win.view)
        showHUD(slot)
        // Not while on macOS: showing a window would bring the app back.
        // Coming back to Linux shows every one of them.
        // Nor while a dialog has the keys: the screen is shown, under it,
        // once that is answered.
        if guestVisible, !NSApp.isHidden, askingSystem == 0 { win.makeKeyAndOrderFront(nil) }
    }

    /// The stutter figures over a screen, as the "hud" default says.
    func showHUD(_ slot: Int) {
        windows[slot]?.view.hud.show(UserDefaults.standard.bool(forKey: "hud")) { [weak self] in
            self?.pacers[slot]?.meter
        }
    }

    func close(_ slot: Int) {
        windows[slot]?.view.onRateChange = nil
        display.trace.detach(slot)
        display.setLayer(nil, for: UInt32(slot))
        pacers.removeValue(forKey: slot)?.stop()
        windows[slot]?.close()
        windows[slot] = nil
    }

    func fail(_ msg: String) -> Never {
        DiskLock.shared.begin(nil)
        FileHandle.standardError.write("Underlay: \(msg)\n".data(using: .utf8)!)
        NSLog("Underlay: %@", msg)
        network?.terminate()
        exit(1)
    }

    func switchDesktop() {
        if askingSystem > 0 {
            if guestVisible { parkGuest() }
            return
        }
        let showing = windows.values.contains { $0.presentedOnCurrentDesktop }
        if guestVisible, showing, !NSApp.isHidden, NSApp.isActive || mixed {
            // Resolve the guest's hotspot while its presentation is still intact.
            releasePointer()
            hideEscape()
            NSApp.hide(nil)
        } else {
            goToLinux()
        }
    }

    /// The app's own shortcuts, Ctrl-Opt-Cmd with: Q shuts the guest down
    /// and returns to the library (again: force off), H switches to
    /// macOS, comma opens the settings, S suspends the guest, R restarts
    /// it, F shows or hides the stutter figures, T starts and ends a frame
    /// trace. W switches between titled and covering windows.
    func chord(_ e: NSEvent) -> Bool {
        guard e.modifierFlags.isSuperset(of: [.control, .option, .command]) else { return false }
        if let practice = library?.model.practice, practice.active {
            practice.state.update(e.modifierFlags, key: e.keyCode, repeating: e.isARepeat)
            return true
        }
        // The list of these has done its work, or was not wanted.
        escapeTimer?.invalidate()
        escapeTimer = nil
        let ours: Set<UInt16> = [0x0C, 0x04, 0x2B, 0x01, 0x0F, 0x03, 0x11, 0x02, UInt16(kVK_ANSI_W)]
        guard ours.contains(e.keyCode) else { return false }
        // A held chord repeats; one press is one act.
        guard !e.isARepeat else { return true }
        switch e.keyCode {
        case 0x0C:
            if stopping {
                NSLog("Underlay: stopping the guest at once")
                vm?.terminate()
            } else {
                guard launched else { return true }
                menuStop()
                if options.bundled, !options.background, vm?.isRunning == true {
                    library?.model.run = .stopping
                    showLibrary()
                }
                if guestVisible, !options.background { parkGuest() }
            }
            hideEscape()
        case 0x04:
            switchDesktop()
        case 0x2B:
            showLibrary(settings: true)
        case 0x01:
            suspendGuest()
        case 0x0F:
            restartGuest()
        case UInt16(kVK_ANSI_W):
            toggleGuestPresentation()
        case 0x03:
            toggleHUD()
        case 0x11:
            toggleTrace()
        case 0x02:
            hideEscape()
            flipDisplayUnderPointer()
        default:
            return false
        }
        return true
    }

    /// Keeps the network helper running while the guest does: if it exits, a new one
    /// takes the same socket and the VM's network device reconnects to it.
    /// Gives up after a few quick failures in a row.
    func watchNetwork(_ net: Process, bridgeInterface: String? = nil, failures: Int = 0) {
        network = net
        let started = Date()
        net.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self, self.network === proc, !self.stopping, self.vm?.isRunning == true else { return }
                let quick = Date().timeIntervalSince(started) < 10
                let failures = quick ? failures + 1 : 0
                let name = bridgeInterface == nil ? "gvproxy" : "bridge helper"
                NSLog("Underlay: %@ exited with %d", name, proc.terminationStatus)
                guard failures < 5 else {
                    NSLog("Underlay: %@ keeps exiting; the guest has no network", name)
                    self.network = nil
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(max(1, failures))) { [weak self] in
                    guard let self, self.network === proc, !self.stopping, self.vm?.isRunning == true else { return }
                    DispatchQueue.global().async { [weak self] in
                        let net: Process
                        do {
                            (net, _) = try bridgeInterface.map { try Bundled.startBridge($0) } ?? Bundled.startNetwork()
                        } catch {
                            DispatchQueue.main.async { if self?.network === proc { self?.network = nil } }
                            NSLog("Underlay: could not restart %@: %@", name, error.localizedDescription)
                            return
                        }
                        DispatchQueue.main.async {
                            guard let self, self.network === proc, !self.stopping, self.vm?.isRunning == true else { net.terminate(); return }
                            self.watchNetwork(net, bridgeInterface: bridgeInterface, failures: failures)
                            if bridgeInterface == nil { Bridge.post("network-ready", []) }
                            // A transmit during startup may have hit libkrun's
                            // one-second reconnect backoff.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                                if bridgeInterface == nil, self?.network === net, net.isRunning { Bridge.post("network-wake", []) }
                            }
                        }
                    }
                }
            }
        }
    }

    /// The guest reset itself: start it again in the same windows.
    func reboot() {
        NSLog("Underlay: the guest rebooted")
        windows.values.forEach { $0.view.setCursor(nil); $0.view.overlay.set(image: nil) }
        let previousNetwork = network
        if previousNetwork?.isRunning == true { previousNetwork?.terminate() }
        network = nil
        boot(afterNetwork: bootedWith?.nativeBridgeInterface == nil ? nil : previousNetwork)
        if library?.model.setup?.phase == .firstBoot {
            library?.model.setup?.boot = .booting
            watchFirstBoot()
        }
    }

    func stop() {
        guard !stopping else { return }
        stopping = true
        restarting = false
        keepPicture()
        // Return the desktop on Quit while Linux flushes its disks.
        // A menu Power Off or a restart still owns the transition.
        if quitting, launched, guestVisible, !options.background {
            parkGuest()
        }
        Gamepads.shared.focusChanged()
        requestPowerOff()
        CameraSharing.shared.detach()
    }

    /// The deadline belongs to this process. A blocked main queue or
    /// another boot must not delay it or redirect it to the next VM.
    func requestPowerOff() {
        DiskLock.shared.begin(nil)
        guard let vm, vm.isRunning else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15) { [weak vm] in
            if let vm, vm.isRunning { vm.terminate() }
        }
        control.requestStop()
    }

    /// Another Underlay is running the guest: bring it forward instead.
    func diskInUse() {
        let me = NSRunningApplication.current
        let other = NSRunningApplication.runningApplications(withBundleIdentifier: me.bundleIdentifier ?? "")
            .first { $0.processIdentifier != me.processIdentifier }
        if let other {
            other.activate()
        } else {
            let alert = NSAlert()
            alert.messageText = "This machine is already running"
            alert.informativeText = "Another program is using its disk. Quit that program, then open Underlay again."
            Ask.run(alert)
        }
        vmGone()
    }

    func startKeyTap() {
        let tap = KeyTap(target: { [weak self] in self?.inputWindow?.view },
                         chord: { [weak self] in self?.chord($0) == true })
        keyTap = tap
        tap.refresh()
        accessWatch = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak tap] _ in
            tap?.refresh()
        }
    }

    /// underlayd ended without the guest powering off: say so, with the
    /// end of its log, and offer to start the guest again.
    func vmFailed(_ proc: Process) {
        let how = proc.terminationReason == .exit ? "exit code \(proc.terminationStatus)" : "signal \(proc.terminationStatus)"
        NSLog("Underlay: the guest stopped by itself (%@)", how)
        hideEscape()
        releasePointer()
        NSApp.presentationOptions = []
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Linux stopped unexpectedly"
        var text = "The virtual machine exited with \(how). As after a power cut, anything not yet saved to disk is lost."
        if options.bundled, let log = try? String(contentsOf: Bundled.underlaydLog, encoding: .utf8) {
            let tail = log.split(separator: "\n").suffix(6).joined(separator: "\n")
            if !tail.isEmpty { text += "\n\n" + tail }
        }
        alert.informativeText = text
        alert.addButton(withTitle: "Start Again")
        alert.addButton(withTitle: "Quit")
        if options.bundled { alert.addButton(withTitle: "Show Logs") }
        switch Ask.run(alert) {
        case .alertFirstButtonReturn:
            if !options.windowed, guestVisible { NSApp.presentationOptions = App.guestPresentation(captured: capture.on) }
            reboot()
        case .alertThirdButtonReturn:
            NSWorkspace.shared.activateFileViewerSelecting([Bundled.underlaydLog, Bundled.consoleLog])
            vmGone()
        default:
            vmGone()
        }
    }

    /// Each run owns one machine. Power Off reopens the library in a
    /// fresh process. Explicit Quit ends both the guest and the app.
    func vmGone() {
        finishBoot()
        if vm?.isRunning == true { vm?.terminate() }
        if network?.isRunning == true { network?.terminate() }
        if !quitting, !openAgain, options.bundled, library?.isVisible == true { openAgain = true }
        vm = nil
        NSApp.terminate(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // Cmd-Tab has no reopen event. Give an empty activation a window
    // without treating it as permission to resume a suspended desktop.
    func applicationDidBecomeActive(_ notification: Notification) {
        guard options.bundled, options.snapshots == nil, !options.background, !launched || parked else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.askingSystem == 0, !self.launched || self.parked, !self.stopping, !self.quitting,
                  NSApp.isActive, !NSApp.isHidden, NSApp.keyWindow == nil,
                  NSApp.modalWindow == nil, self.library?.isVisible != true else { return }
            self.showLibrary()
        }
    }

    /// A click on the Dock's icon: the library if it shows, else Linux.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard options.bundled, !options.background else { return true }
        if !launched || library?.isVisible == true {
            if let library, library.isVisible { library.show() } else { showLibrary() }
        } else {
            goToLinux()
        }
        return false
    }

    func applicationWillTerminate(_ note: Notification) {
        ImageBuild.cancel()
        openAgainAfterExit()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if library?.model.cancelWriteBeforeQuit({ NSApp.terminate(nil) }) == true { return .terminateCancel }
        guard preparingBoot || vm?.isRunning == true else { return .terminateNow }
        // Quit can arrive while a menu Power Off is still in progress.
        openAgain = false
        quitting = true
        stop()
        return .terminateCancel
    }
}

let options = Options.parse(CommandLine.arguments)
if options.bundled {
    // What the app says of itself, beside underlayd's and the console's
    // logs: opened from the Finder it has nowhere else to say it.
    let log = Bundled.underlaydLog.deletingLastPathComponent().appendingPathComponent("app.log")
    try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
    freopen(log.path, "w", stderr)
}
let app = NSApplication.shared
let delegate = App(options: options)
app.delegate = delegate
app.run()
