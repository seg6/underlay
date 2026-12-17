// A fresh disk has an independent recovery passphrase and a random key.
// Only a user who requests Touch ID keeps the random key after setup.
import AppKit
import LocalAuthentication
import Security

struct DiskCreation {
    let volume = UUID().uuidString.lowercased()
    let key: Data
    let passphrase: Data
    let remember: Bool

    static func problem(_ first: String, _ second: String) -> String? {
        if first.isEmpty { return "" }
        if first.count < 8 { return "Use at least eight characters." }
        if first.utf8.count > 1024 || first.contains("\0") || first.contains(where: \.isNewline) {
            return "Use a single line of up to 1,024 bytes."
        }
        if !first.utf8.elementsEqual(second.utf8) { return second.isEmpty ? "" : "The passphrases don’t match." }
        return nil
    }

    init(passphrase: String, remember: Bool) throws {
        guard DiskCreation.problem(passphrase, passphrase) == nil else { throw CocoaError(.validationMissingMandatoryProperty) }
        var bytes = Data(count: 64)
        let result = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 64, $0.baseAddress!) }
        guard result == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(result)) }
        self.key = bytes
        self.passphrase = Data(passphrase.utf8)
        self.remember = remember
    }
}

/// One boot, one outstanding challenge. Ending this session invalidates
/// both a delayed biometric callback and an already open recovery dialog.
final class DiskUnlock {
    enum Authentication {
        case approved, recover, cancel

        static func outcome(success: Bool, error: LAError.Code?) -> Self {
            switch error {
            case .userCancel, .appCancel, .systemCancel: return .cancel
            case nil where success: return .approved
            default: return .recover
            }
        }
    }
    private let volume: String
    private var firstKey: Data?
    private var next = 1
    private var pending: Int?
    private var prompted = false
    private let hasKey: () -> Bool
    private let authenticate: (@escaping (Authentication) -> Void) -> Void
    private let readKey: () -> Data?
    private let recover: (Bool, Int) -> Data?
    private let reply: (String, Data?) -> Void

    init(volume: String, firstKey: Data? = nil, hasKey: @escaping () -> Bool,
         authenticate: @escaping (@escaping (Authentication) -> Void) -> Void,
         readKey: @escaping () -> Data?, recover: @escaping (Bool, Int) -> Data?,
         reply: @escaping (String, Data?) -> Void) {
        self.volume = volume
        self.firstKey = firstKey
        self.hasKey = hasKey
        self.authenticate = authenticate
        self.readKey = readKey
        self.recover = recover
        self.reply = reply
    }

    func end() {
        firstKey = nil
        pending = nil
        next = 0
    }

    func ask(_ fields: [String], active: @escaping () -> Bool) {
        guard fields.count == 4, let id = UInt32(fields[0]), id > 0,
              fields[1] == "unlock", fields[2] == volume,
              let attempt = Int(fields[3]), (1...5).contains(attempt),
              attempt == next, pending == nil, active() else { return }
        pending = attempt
        func answer(_ data: Data?) {
            guard pending == attempt, active() else { return }
            pending = nil
            next = data == nil ? 0 : attempt + 1
            reply(fields[0], data)
        }
        if let key = firstKey {
            firstKey = nil
            answer(key)
            return
        }
        let finish: (Authentication) -> Void = { [weak self] result in
            guard let self, self.pending == attempt, active() else { return }
            if result == .cancel {
                answer(nil)
            } else if result == .approved, let key = self.readKey(), key.count == 64 {
                answer(key)
            } else {
                let pass = self.recover(self.prompted, 6 - attempt)
                self.prompted = true
                answer(pass)
            }
        }
        if attempt == 1 && hasKey() {
            authenticate(finish)
        } else {
            finish(.recover)
        }
    }
}

final class DiskLock {
    static let shared = DiskLock()
    private weak var process: Process?
    private var firstBoot: (volume: String, key: Data)?
    private var session: DiskUnlock?
    private var context: LAContext?
    private weak var dialog: NSWindow?
    private static let service = "io.github.seg6.underlay.disk"

    /// What is asked here is asked over the guest's screens, which are above
    /// the menu bar's own level, and the Mac's prompts cannot be raised over
    /// them: without these the box is behind them, where it cannot be typed
    /// into, and the app takes the front back mid-answer.
    private var app: App? { NSApp.delegate as? App }

    /// Runs an alert of the app's own with the guest's screens out of the way
    /// while it is up, it being answered before this returns.
    @discardableResult
    private func asking<T>(_ body: () -> T) -> T {
        guard let app else { return body() }
        return app.holdingGuest(body)
    }

    private static func query(_ volume: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: volume]
    }

    private static func key(for volume: String) -> Data? {
        var q = query(volume)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    static var touchAvailable: Bool {
        let context = LAContext()
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    static func hasKey(_ volume: String) -> Bool {
        SecItemCopyMatching(query(volume) as CFDictionary, nil) == errSecSuccess
    }

    static func forget(_ volume: String) throws {
        let status = SecItemDelete(query(volume) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    func created(_ creation: DiskCreation) {
        firstBoot = (creation.volume, creation.key)
        guard creation.remember else { return }
        var q = DiskLock.query(creation.volume)
        q[kSecValueData] = creation.key
        q[kSecAttrLabel] = "Underlay disk key"
        if SecItemAdd(q as CFDictionary, nil) != errSecSuccess {
            let alert = NSAlert()
            alert.messageText = "Couldn’t save the disk key"
            alert.informativeText = "Your disk is encrypted. Use your disk passphrase at the next start."
            app?.alertAboveGuest(alert)
            asking { alert.runModal() }
        }
    }

    func begin(_ vm: Process?) {
        session?.end()
        session = nil
        context?.invalidate()
        context = nil
        if let dialog, NSApp.modalWindow === dialog { NSApp.abortModal() }
        process = vm
        defer { firstBoot = nil }
        guard vm != nil, let volume = Machines.current.encryptedVolume else { return }
        session = DiskUnlock(
            volume: volume, firstKey: firstBoot?.volume == volume ? firstBoot?.key : nil,
            hasKey: { DiskLock.hasKey(volume) },
            authenticate: { [weak self] done in self?.touch(done) },
            readKey: { DiskLock.key(for: volume) },
            recover: { [weak self] again, remaining in self?.passphrase(again: again, remaining: remaining) }
        ) { id, data in
            let keys = data.map { [$0.map { String(format: "%02x", $0) }.joined()] } ?? []
            Bridge.post("disk-keys", [id] + keys)
        }
    }

    func asked(_ fields: [String], from control: Control) {
        guard let vm = process else { return }
        session?.ask(fields) { [weak self] in
            self?.process === vm && vm.isRunning && Bridge.current === control &&
                control.connected(to: vm.processIdentifier)
        }
    }

    private func touch(_ done: @escaping (DiskUnlock.Authentication) -> Void) {
        let context = LAContext()
        context.localizedFallbackTitle = "Use Disk Passphrase"
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return done(.recover) }
        self.context = context
        NSApp.activate(ignoringOtherApps: true)
        // The Mac's own prompt, up until it is answered: the guest's screens
        // stay out of the way for as long as it is, and no longer.
        app?.beginAskingSystem()
        context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: "unlock the Linux disk") { [weak self] ok, error in
            DispatchQueue.main.async {
                // The box for the passphrase, should this have taken no, comes
                // up under this hold, and the guest goes back once it is
                // answered rather than between the two.
                defer { (NSApp.delegate as? App)?.endAskingSystem() }
                guard let self, self.context === context else { return }
                self.context = nil
                done(.outcome(success: ok, error: (error as? LAError)?.code))
            }
        }
    }

    private func passphrase(again: Bool, remaining: Int) -> Data? {
        let alert = NSAlert()
        alert.messageText = again ? "Wrong passphrase" : "The disk is locked"
        alert.informativeText = "Enter the disk passphrase for “\(Machines.current.name)”. " +
            (remaining == 1 ? "Last attempt before this machine shuts down." : "\(remaining) attempts remaining.")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        alert.accessoryView = field
        let unlock = alert.addButton(withTitle: "Unlock")
        unlock.isEnabled = false
        alert.addButton(withTitle: "Cancel")
        let observer = NotificationCenter.default.addObserver(forName: NSControl.textDidChangeNotification, object: field, queue: nil) { _ in
            unlock.isEnabled = !field.stringValue.isEmpty && field.stringValue.utf8.count <= 1024
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            field.stringValue = ""
            dialog = nil
        }
        alert.window.initialFirstResponder = field
        dialog = alert.window
        app?.alertAboveGuest(alert)
        NSApp.activate(ignoringOtherApps: true)
        return asking {
            guard alert.runModal() == .alertFirstButtonReturn, unlock.isEnabled else { return nil }
            return Data(field.stringValue.utf8)
        }
    }
}
