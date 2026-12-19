// What the app and a Linux desktop say to each other that is neither the
// machine's nor one desktop's: a notice Linux posted, what plays on the
// Mac. Each is a topic and text fields in a bridge frame, which underlayd
// only carries to the guest's agent (underlay-proto, `Bridge`; the
// agent's `desk`). A topic this build does not know is dropped.
import AppKit
import Combine
import LocalAuthentication
import UserNotifications

enum Bridge {
    /// Set by the app to the control socket's send.
    static weak var current: Control? {
        didSet { if oldValue !== current { pointerLayout = nil; pointerPosition = nil } }
    }
    private(set) static var pointerLayout: PointerLayout?
    /// Hyprland's logical pointer position, when the desktop reports it.
    private(set) static var pointerPosition: CGPoint?
    static var send: (Data) -> Void = { _ in }

    // A replacement agent can answer on the same VM control socket.
    private(set) static var agentConnection: UInt64 = 0
    static var setupReply: (([String]) -> Void)?

    static func post(_ topic: String, _ fields: [String]) {
        var p = Data([UInt8(topic.utf8.count)])
        p.append(contentsOf: topic.utf8)
        p.append(contentsOf: fields.joined(separator: "\0").utf8)
        guard p.count <= Proto.maxPayload else { return }
        if !topic.hasPrefix("disk"), topic != "share-live-v1", topic != Gamepads.topic,
           ProcessInfo.processInfo.environment["UNDERLAY_TRACE_BRIDGE"] != nil {
            NSLog("Underlay: bridge out: %@ %@", topic, fields.joined(separator: " | "))
        }
        send(Proto.frame(.bridge, p))
    }

    /// A bridge frame's payload, on the control socket's thread.
    static func receive(_ payload: Data, from control: Control) {
        guard let n = payload.first.map(Int.init), n > 0, payload.count >= 1 + n,
              let topic = String(data: payload.dropFirst().prefix(n), encoding: .utf8),
              let text = String(data: payload.dropFirst(1 + n), encoding: .utf8) else { return }
        let fields = text.components(separatedBy: "\0")
        if !topic.hasPrefix("disk"), topic != "share-live-v1", topic != Gamepads.topic,
           ProcessInfo.processInfo.environment["UNDERLAY_TRACE_BRIDGE"] != nil {
            NSLog("Underlay: bridge: %@ %@", topic, fields.joined(separator: " | "))
        }
        DispatchQueue.main.async {
            guard control === current else { return }
            switch topic {
            case "share-live-v1": LiveShares.current?.receive(fields)
            case "shares-v1": ShareMounts.current?.receive(fields)
            case "setup-v1": setupReply?(fields)
            case "pointer-layout-v1":
                pointerLayout = PointerLayout(fields)
                if pointerLayout == nil { pointerPosition = nil }
            case "pointer-position-v1":
                if fields.count >= 2, let x = Double(fields[0]), let y = Double(fields[1]) {
                    pointerPosition = CGPoint(x: x, y: y)
                } else {
                    pointerPosition = nil
                }
            case "ready":
                pointerLayout = nil
                pointerPosition = nil
                agentConnection &+= 1
                Gamepads.shared.ready()
                Focus.shared.resend()
                Media.shared.resend()
                Touch.shared.resend()
            case "disk": DiskLock.shared.asked(fields, from: control)
            case "touch": Touch.shared.ask(fields)
            case "touch-cancel": Touch.shared.cancel(fields.first ?? "")
            case "notice": Notices.shared.show(fields)
            case "mesa": if let v = fields.first, !v.isEmpty { Machines.update { $0.mesa = v } }
            case "media-cmd": Media.shared.command(fields.first ?? "")
            default: break
            }
        }
    }
}

/// Whether Linux has the person's input (`focus`: "yes" or "no"). While it
/// has not, the agent's helper holds an idle inhibitor in each session, so
/// time spent in macOS is not counted as idle there and Linux does not dim
/// or lock behind it: the Mac's own idle timer and lock cover the machine.
/// Through the desktops' common interfaces, so a disk brought from
/// elsewhere is covered as much as one the app set up.
final class Focus {
    static let shared = Focus()
    private var sent: Bool?
    var has: () -> Bool = { false }

    /// Once a second, and when Linux has just started.
    func check() {
        let now = has()
        guard now != sent else { return }
        sent = now
        Bridge.post("focus", [now ? "yes" : "no"])
    }

    func resend() {
        sent = nil
        check()
    }
}

/// Linux's notices on the Mac, while Linux is out of sight: in front, its
/// own desktop shows them. `noticesOnMac` in the defaults, on unless
/// switched off.
final class Notices: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notices()
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "noticesOnMac") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "noticesOnMac") }
    }

    func start() {
        UNUserNotificationCenter.current().delegate = self
    }

    static func opensLinux(action: String, session: String?, current: String?) -> Bool {
        action == UNNotificationDefaultActionIdentifier && session != nil && session == current
    }

    private var asked = false
    /// Linux is not trusted to fill the Mac's screen: a few at a time.
    private var recent: [Date] = []

    func show(_ fields: [String]) {
        // Without a bundle there is no notification centre to post to.
        guard Notices.enabled, Bundled.isBundle, !NSApp.isActive, fields.count >= 3, let session = Bridge.current?.noticeSession else { return }
        let now = Date()
        recent.removeAll { now.timeIntervalSince($0) > 10 }
        guard recent.count < 5 else { return }
        recent.append(now)
        let centre = UNUserNotificationCenter.current()
        let post = {
            guard Bridge.current?.noticeSession == session, Notices.enabled else { return }
            let content = UNMutableNotificationContent()
            content.userInfo = ["session": session]
            content.title = fields[1].isEmpty ? fields[0] : fields[1]
            if !fields[1].isEmpty, !fields[0].isEmpty { content.subtitle = fields[0] }
            content.body = fields[2]
            centre.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
        if asked { post(); return }
        asked = true
        centre.requestAuthorization(options: [.alert]) { granted, _ in
            if granted { DispatchQueue.main.async(execute: post) }
        }
    }

    /// A click on one comes back to Linux.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let action = response.actionIdentifier
        let session = response.notification.request.content.userInfo["session"] as? String
        DispatchQueue.main.async {
            defer { done() }
            guard action == UNNotificationDefaultActionIdentifier, let app = NSApp.delegate as? App else { return }
            // An old banner must never wake a different machine.
            if Self.opensLinux(action: action, session: session, current: Bridge.current?.noticeSession) {
                app.recordDesktop(.notification)
                app.goToLinux()
            } else if !app.launched || !app.guestVisible || !NSApp.isActive {
                app.showLibrary()
            }
        }
    }
}

/// Spotify and Music publish playback changes without requiring Automation
/// access. Only a playback command from Linux may prompt for that access.
final class Media: NSObject {
    static let shared = Media()

    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: "mediaInLinux") as? Bool ?? true
    }

    static var enabled: Bool {
        get { isEnabled(in: .standard) }
        set {
            UserDefaults.standard.set(newValue, forKey: "mediaInLinux")
            shared.resend()
        }
    }

    /// Check only on the script queue. An unanswered permission request
    /// leaves playback discovery to the next notification from the player.
    private static func canReadPlayer(_ id: String) -> Bool {
        let target = NSAppleEventDescriptor(bundleIdentifier: id)
        let any = AEEventClass(typeWildCard)
        return AEDeterminePermissionToAutomateTarget(target.aeDesc, any, any, false) == noErr
    }

    private struct Source {
        let id: String
        let name: String
        let notification: String
        let lengthKey: String
        /// AppleScript for the track's length in milliseconds.
        let length: String
    }

    private static let sources = [
        Source(id: "com.spotify.client", name: "Spotify", notification: "com.spotify.client.PlaybackStateChanged",
               lengthKey: "Duration", length: "(duration of current track)"),
        Source(id: "com.apple.Music", name: "Music", notification: "com.apple.Music.playerInfo",
               lengthKey: "Total Time", length: "((duration of current track) * 1000)"),
    ]

    /// The fields last sent, and whose they are.
    private var current: (source: String, fields: [String])?
    private let scripts = DispatchQueue(label: "underlay.media")

    private override init() {
        super.init()
        // Delivered at once: by default an application that is not in
        // front hears these only when it next is, and Linux is the one
        // that is out of sight while a Mac player is being used.
        for s in Media.sources {
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(heard(_:)),
                                                                name: Notification.Name(s.notification), object: nil,
                                                                suspensionBehavior: .deliverImmediately)
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if let self, let id = app?.bundleIdentifier, id == self.current?.source { self.set(nil) }
        }
    }

    private static func clean(_ s: Any?) -> String {
        ((s as? String) ?? "").replacingOccurrences(of: "\0", with: "")
    }

    @objc private func heard(_ n: Notification) {
        guard let s = Media.sources.first(where: { $0.notification == n.name.rawValue }) else { return }
        let info = n.userInfo ?? [:]
        DispatchQueue.main.async { self.heard(s, info) }
    }

    private func heard(_ s: Source, _ info: [AnyHashable: Any]) {
        let state = (info["Player State"] as? String ?? "").lowercased()
        guard state == "playing" || state == "paused" else {
            if current?.source == s.id { set(nil) }
            return
        }
        // A paused player does not take the place of one that plays.
        if state == "paused", let c = current, c.source != s.id, c.fields.first == "playing" { return }
        let ms = (info[s.lengthKey] as? NSNumber)?.doubleValue ?? 0
        let at = (info["Playback Position"] as? NSNumber)?.doubleValue ?? 0
        set((s.id, [state, Media.clean(info["Name"]), Media.clean(info["Artist"]), Media.clean(info["Album"]),
                    String(Int64(ms * 1000)), String(Int64(at * 1_000_000)), s.name]))
    }

    private func set(_ now: (source: String, fields: [String])?) {
        current = now
        guard Media.enabled else { return }
        Bridge.post("media", now?.fields ?? ["none"])
    }

    /// Send the current track when Linux connects or the setting changes.
    func resend() {
        guard Media.enabled else {
            Bridge.post("media", ["none"])
            return
        }
        if let current {
            Bridge.post("media", current.fields)
            return
        }
        Bridge.post("media", ["none"])
        for s in Media.sources where !NSRunningApplication.runningApplications(withBundleIdentifier: s.id).isEmpty {
            let script = """
            tell application id "\(s.id)"
                set s to player state as text
                if s is "stopped" then return s
                return s & tab & (name of current track) & tab & (artist of current track) & tab & (album of current track) & tab & \(s.length) & tab & (player position)
            end tell
            """
            scripts.async { [weak self] in
                guard Media.enabled, Media.canReadPlayer(s.id), let text = Media.run(script) else { return }
                let f = text.components(separatedBy: "\t")
                guard f.count == 6, f[0] == "playing" || f[0] == "paused" else { return }
                let ms = Double(f[4].replacingOccurrences(of: ",", with: ".")) ?? 0
                let at = Double(f[5].replacingOccurrences(of: ",", with: ".")) ?? 0
                DispatchQueue.main.async {
                    guard let self, self.current == nil || f[0] == "playing" else { return }
                    self.set((s.id, [f[0], Media.clean(f[1]), Media.clean(f[2]), Media.clean(f[3]),
                                     String(Int64(ms * 1000)), String(Int64(at * 1_000_000)), s.name]))
                }
            }
        }
    }

    /// A media key or a panel's button in Linux.
    func command(_ name: String) {
        let verbs = ["play": "play", "pause": "pause", "playpause": "playpause", "stop": "pause",
                     "next": "next track", "previous": "previous track"]
        guard Media.enabled, let verb = verbs[name], let id = current?.source,
              !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty else { return }
        scripts.async {
            guard Media.enabled else { return }
            _ = Media.run("tell application id \"\(id)\" to \(verb)")
        }
    }

    private static func run(_ source: String) -> String? {
        var failure: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&failure)
        if let failure { NSLog("Underlay: media: %@", failure[NSAppleScript.errorMessage] as? String ?? "AppleScript failed") }
        return result?.stringValue
    }
}

/// Linux authentication is separate from saving a disk key in Keychain.
/// Follow enrollment until the user explicitly picks a preference.
final class Touch: ObservableObject {
    static let shared = Touch()
    private let defaults: UserDefaults
    @Published private(set) var available: Bool
    @Published private var preference: Bool?

    init(defaults: UserDefaults = .standard, enrolled: Bool = Touch.isEnrolled) {
        self.defaults = defaults
        available = enrolled
        preference = defaults.object(forKey: "touchID") as? Bool
    }

    var enabled: Bool {
        get { preference ?? available }
        set {
            preference = newValue
            defaults.set(newValue, forKey: "touchID")
            resend()
        }
    }

    private static var isEnrolled: Bool {
        var error: NSError?
        let ready = LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        // Temporary lockout still means a finger is enrolled. Each prompt
        // checks availability again and falls back to the Linux password.
        return ready || (error as? LAError)?.code == .biometryLockout
    }

    func refreshEnrollment(_ now: Bool = Touch.isEnrolled) {
        guard now != available else { return }
        available = now
        if preference == nil { resend() }
    }

    private var current: (id: String, context: LAContext)?
    /// A screen locker's requests, which wait for someone to be at the
    /// keyboard: a locker asks when it locks, which is when they leave.
    private var held: [[String]] = []
    private var lastInput = 0.0

    func resend() {
        Bridge.post("touch-config", [enabled ? "on" : "off"])
        if !enabled {
            current?.context.invalidate()
            held.forEach { Bridge.post("touch-result", [$0[0], "no"]) }
            held = []
            holding = false
        }
    }

    /// Read from any thread; set on the main one.
    private var holding = false

    /// A key, a touch or the pointer in Linux: someone is there. From any
    /// thread, and often: it does nothing unless a locker waits.
    func presence() {
        lastInput = ProcessInfo.processInfo.systemUptime
        guard holding else { return }
        DispatchQueue.main.async { [self] in
            guard !held.isEmpty, current == nil, NSApp.isActive else { return }
            let f = held.removeFirst()
            holding = !held.isEmpty
            show(f)
        }
    }

    private static func word(_ s: String) -> String {
        String(s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) }
            .prefix(32).map(Character.init))
    }

    /// A number, the service, the user who is to prove themself, who asks.
    func ask(_ f: [String]) {
        guard f.count >= 3 else { return }
        guard f.count > 4, f[4] == "wait" else { return show(f) }
        guard enabled else { return Bridge.post("touch-result", [f[0], "no"]) }
        if NSApp.isActive, current == nil, ProcessInfo.processInfo.systemUptime - lastInput < 3 { return show(f) }
        // Linux is not trusted to keep the Mac busy: a few at most.
        if held.count >= 4 { Bridge.post("touch-result", [held.removeFirst()[0], "no"]) }
        held.append(f)
        holding = true
    }

    private func show(_ f: [String]) {
        let id = f[0]
        let no = { Bridge.post("touch-result", [id, "no"]) }
        // Only what the person is looking at may ask for their finger,
        // and one at a time.
        guard enabled, NSApp.isActive, current == nil else { return no() }
        let context = LAContext()
        // No way round by the Mac's password: Linux's own is the other way.
        context.localizedFallbackTitle = ""
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return no() }
        let service = Touch.word(f[1]), user = Touch.word(f[2])
        guard !service.isEmpty, !user.isEmpty else { return no() }
        current = (id, context)
        context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                               localizedReason: f.count > 4 ? "unlock Linux for \(user)" : "approve \(service) for \(user) in Linux") { [weak self] ok, _ in
            DispatchQueue.main.async {
                if self?.current?.id == id { self?.current = nil }
                Bridge.post("touch-result", [id, ok ? "ok" : "no"])
                // The prompt took the keyboard; Linux has it back.
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    /// Whoever asked in Linux gave up.
    func cancel(_ id: String) {
        held.removeAll { $0[0] == id }
        holding = !held.isEmpty
        if current?.id == id { current?.context.invalidate() }
    }
}
