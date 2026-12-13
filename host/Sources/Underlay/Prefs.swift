// The Mac's time zone. Sent when the guest boots and whenever it changes.
// It can be left to the guest:
//
//   defaults write <bundle id> followTimeZone -bool NO
import Foundation

final class MacPrefs {
    private let send: (Data) -> Void
    private var observers: [NSObjectProtocol] = []

    init(send: @escaping (Data) -> Void) { self.send = send }

    /// Main thread.
    func start() {
        let local = NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange,
                                                           object: nil, queue: .main) { [weak self] _ in
            self?.resend()
        }
        observers = [local]
    }

    func resend() {
        let d = UserDefaults.standard
        let follow = { (key: String) in d.object(forKey: key) as? Bool ?? true }
        NSTimeZone.resetSystemTimeZone()
        let tz = follow("followTimeZone") ? TimeZone.current.identifier : nil
        send(Proto.prefs(timezone: tz, naturalScroll: nil))
    }
}
