// The Linux installations the app keeps, one folder each:
//
//   Application Support/Underlay/machines/ID/machine.json   name, distribution,
//                                                            processors, memory,
//                                                            disk size, shared
//                                                            folders
//   Application Support/Underlay/machines/ID/disk.img       its disk
//   Application Support/Underlay/machines/ID/disks/         disk images made
//                                                            for it (Disks.swift)
//
// One runs at a time: the one the defaults name ("machine"), which the
// settings window and the menu bar change. Changing it shuts the running
// guest down and opens the app again on the other. A machine without a disk
// is new: the app's start gives it the first run. What is not a machine's
// own (the clipboard, what follows the Mac, the keys) is the app's and the
// same for all of them, and so is the cache of compiled shaders.
//
// An install from before machines had its disk at Underlay/disk.img and its
// settings in the defaults; `adopt` makes that the first machine.
import Foundation

struct Machine: Codable, Equatable, Identifiable {
    /// The folder's name; never changes.
    var id: String
    var name: String
    /// 0: the app's default for this Mac.
    var cpus = 0
    var memoryMiB = 0
    var nested: Bool?
    var startNested: Bool { nested == true }
    var bridgeInterface: String?
    var diskGiB = 0
    var effectiveCPUs: Int { cpus > 0 ? cpus : max(2, ProcessInfo.processInfo.activeProcessorCount - 2) }
    var effectiveMemoryMiB: Int { memoryMiB > 0 ? memoryMiB : Int(ProcessInfo.processInfo.physicalMemory / 2 / (1 << 20)) }
    var effectiveDiskGB: Int { diskGiB > 0 ? diskGiB : 128 }
    var shares: [SharedFolder] = []
    /// Disk images besides its own (Disks.swift); nil for none.
    var disks: [AttachedDisk]?
    var attachedDisks: [AttachedDisk] {
        get { disks ?? [] }
        set { disks = newValue.isEmpty ? nil : newValue }
    }
    var created = Date()
    /// Which distribution, as Distro names them or as the system on an
    /// imported disk names itself; none is Arch, as every machine was
    /// before there were others.
    var distro: String?
    /// The system's own name for itself ("Fedora Linux 45"), once known.
    var system: String?
    /// The desktop the first run set up.
    var desktop: String?
    /// Non-nil until the first session or login screen has been observed.
    /// No account credentials are persisted on the Mac.
    var pendingAutologin: Bool?
    /// Root device, filesystem and security module reported by the image builder.
    var kernelArguments: String?
    /// A LUKS UUID only. Neither disk credential belongs in machine.json.
    var encryptedVolume: String?
    /// A disk image to make the machine's disk from at its first start,
    /// in place of a distribution.
    var importing: String?
    /// Whose each display is (Screens' keys to "linux" or "mac") for this
    /// machine alone; nil follows the app's settings, as does a display
    /// missing here.
    var displays: [String: String]?
    /// The Mesa the system draws with, as its agent last said ("none"
    /// without a Venus driver); nil until it has.
    var mesa: String?

    /// The oldest Mesa known to draw right here, Debian 13's from its
    /// backports: its own 25.0 leaves Plasma's compositor drawing nothing
    /// and Firefox drawing wrongly.
    static let oldestMesa = [26, 1]

    /// The Mesa it last reported, when that is too old to draw right. No
    /// Venus driver at all ("none") matters only where there is a desktop
    /// to draw: a machine set up without one has none to begin with.
    var oldMesa: String? {
        guard let mesa, mesa != "none" || desktop.flatMap(Desktop.init(name:)) != Desktop.none else { return nil }
        let parts = mesa.split(separator: ".").compactMap { Int($0) }
        guard mesa == "none" || (parts.count >= 2 && parts.lexicographicallyPrecedes(Machine.oldestMesa)) else { return nil }
        return mesa
    }

    var kind: Distro? { Distro(rawValue: distro ?? "arch") }

    /// What the machine runs, in a line: "Fedora Linux 45, GNOME".
    var summary: String {
        let name = system ?? kind?.title ?? distro ?? "Linux"
        guard let d = desktop.flatMap(Desktop.init(name:)), d != .none else { return name }
        return "\(name), \(d.title)"
    }

    var folder: URL { Machines.root.appendingPathComponent(id) }
    var disk: URL { folder.appendingPathComponent("disk.img") }
    var installed: Bool { FileManager.default.fileExists(atPath: disk.path) }

    /// The blocks the disk has on the Mac, not its length. A copy shares
    /// its blocks with what it was copied from until either changes them,
    /// and both count them.
    var diskUsedBytes: UInt64 {
        var st = stat()
        guard stat(disk.path, &st) == 0 else { return 0 }
        return UInt64(st.st_blocks) * 512
    }

    /// Where the app puts the disk images it makes for this machine.
    var diskFolder: URL { folder.appendingPathComponent("disks") }

    /// The path of `url` inside the machine's folder, if it is in it.
    func ownFile(_ url: URL) -> String? {
        let base = folder.standardizedFileURL.path + "/"
        let path = url.standardizedFileURL.path
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : nil
    }

    /// The screen as it last was, kept for the library.
    var preview: URL { folder.appendingPathComponent("preview.png") }

    /// A host name from the machine's: letters, digits and hyphens.
    var hostName: String {
        let mapped = name.lowercased().unicodeScalars.map { s -> Character in
            ("a"..."z").contains(s) || ("0"..."9").contains(s) ? Character(s) : "-"
        }
        let parts = String(mapped).split(separator: "-", omittingEmptySubsequences: true)
        let host = String(parts.joined(separator: "-").prefix(63))
        return host.isEmpty ? "underlay" : host
    }
}

enum Machines {
    static var root: URL { Bundled.support.appendingPathComponent("machines") }
    private static let fm = FileManager.default
    private static var cached: Machine?
    /// A development run (underlayd and its disk named on the command line)
    /// has one machine that is nowhere on disk, and leaves the app's alone.
    private static let kept = Bundled.isBundle

    private static func file(_ id: String) -> URL { root.appendingPathComponent(id).appendingPathComponent("machine.json") }

    private static func load(_ id: String) -> Machine? {
        guard let data = try? Data(contentsOf: file(id)), var m = try? decoder.decode(Machine.self, from: data) else { return nil }
        m.id = id
        return m
    }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    static func save(_ m: Machine) {
        if cached?.id == m.id { cached = m }
        guard kept else { return }
        do {
            try fm.createDirectory(at: m.folder, withIntermediateDirectories: true)
            try encoder.encode(m).write(to: file(m.id), options: .atomic)
        } catch {
            NSLog("Underlay: machine %@ not saved: %@", m.id, error.localizedDescription)
        }
    }

    /// Every machine, in the order the library was given by hand, and
    /// after those, oldest first.
    static var all: [Machine] {
        guard kept else { return [current] }
        let ids = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        let byAge = ids.compactMap(load).sorted { ($0.created, $0.id) < ($1.created, $1.id) }
        let place = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return byAge.enumerated().sorted {
            (place[$0.element.id] ?? Int.max, $0.offset) < (place[$1.element.id] ?? Int.max, $1.offset)
        }.map(\.element)
    }

    /// The library's order, as machine ids; one not in it goes last.
    static var order: [String] {
        get { UserDefaults.standard.stringArray(forKey: "machineOrder") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "machineOrder") }
    }

    /// The machine this run of the app is for. Settled once: a change of
    /// the default is for the next run.
    static var current: Machine {
        if let cached { return cached }
        guard kept else {
            let m = Machine(id: "development", name: "Linux")
            cached = m
            return m
        }
        adopt()
        let all = all
        let wanted = UserDefaults.standard.string(forKey: "machine")
        let m = all.first { $0.id == wanted } ?? all.first ?? create(name: "Linux")
        UserDefaults.standard.set(m.id, forKey: "machine")
        cached = m
        return m
    }

    /// Changes the running machine's own settings.
    static func update(_ change: (inout Machine) -> Void) {
        var m = current
        change(&m)
        guard m != current else { return }
        save(m)
    }

    /// Edit only the selected machine, preserving unrelated changes made
    /// since its editor opened. Never recreate a deleted machine.
    static func edit(_ id: String, _ change: (inout Machine) -> Void) throws -> Machine {
        guard kept else {
            if current.id == id { update(change) }
            return current
        }
        let m = try editFile(file(id), id: id, change)
        if cached?.id == id { cached = m }
        return m
    }

    static func editFile(_ url: URL, id: String, _ change: (inout Machine) -> Void) throws -> Machine {
        var m = try decoder.decode(Machine.self, from: Data(contentsOf: url))
        m.id = id
        change(&m)
        try encoder.encode(m).write(to: url, options: .atomic)
        return m
    }

    /// The machine the app opens next.
    static func select(_ id: String) {
        if kept { UserDefaults.standard.set(id, forKey: "machine") }
    }

    /// The machine the library shows and starts, while no guest runs in
    /// this run of the app: it is the current one from here on.
    /// A machine's name changed: the current one is read again.
    static func renamed() { cached = nil }

    static func use(_ id: String) {
        guard kept, cached?.id != id else { return }
        UserDefaults.standard.set(id, forKey: "machine")
        cached = nil
    }

    /// Machines that never got a disk (a first run that was closed) are
    /// only a name: they go, except `keeping`.
    static func prune(keeping: String? = nil) {
        guard kept else { return }
        for m in all where !m.installed && m.id != keeping && m.id != cached?.id
            && !fm.fileExists(atPath: m.disk.appendingPathExtension("partial").path) {
            try? fm.removeItem(at: m.folder)
        }
    }

    /// Removes a machine the library made and gave up on, the current one
    /// included.
    static func discard(_ id: String) {
        guard kept else { return }
        CameraSharing.shared.forget(id)
        if cached?.id == id { cached = nil }
        try? fm.removeItem(at: root.appendingPathComponent(id))
        if UserDefaults.standard.string(forKey: "machine") == id { UserDefaults.standard.removeObject(forKey: "machine") }
    }

    static func name(free wanted: String, among taken: [String]) -> String {
        let base = wanted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Linux" : wanted.trimmingCharacters(in: .whitespacesAndNewlines)
        var name = base
        var n = 2
        while taken.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            name = "\(base) \(n)"
            n += 1
        }
        return name
    }

    private static func freeID(_ name: String) -> String {
        let base = Machine(id: "", name: name).hostName
        var id = base
        var n = 2
        while fm.fileExists(atPath: root.appendingPathComponent(id).path) {
            id = "\(base)-\(n)"
            n += 1
        }
        return id
    }

    /// A new machine without a disk; its first start is a first run.
    @discardableResult
    static func create(name: String) -> Machine {
        let name = Self.name(free: name, among: all.map(\.name))
        let m = Machine(id: freeID(name), name: name)
        save(m)
        return m
    }

    static func rename(_ id: String, to name: String) {
        guard var m = load(id) else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != m.name else { return }
        m.name = Self.name(free: name, among: all.filter { $0.id != id }.map(\.name))
        save(m)
    }

    /// A copy of a machine as it is on disk: APFS shares the blocks, so it
    /// takes a moment and no room until the two differ. Not of a running
    /// machine, whose disk is mid-write.
    static func duplicate(_ id: String) throws -> Machine {
        guard let src = load(id) else { throw CocoaError(.fileNoSuchFile) }
        var m = src
        m.name = name(free: "\(src.name) copy", among: all.map(\.name))
        m.id = freeID(m.name)
        m.created = Date()
        try fm.createDirectory(at: m.folder, withIntermediateDirectories: true)
        do {
            // The clone needs its boot arguments and volume UUID, too.
            if src.installed { try fm.copyItem(at: src.disk, to: m.disk) }
            // Images made for the machine are its own and copied with it;
            // others stay shared, and only one machine at a time can use
            // one (underlayd locks it).
            let folder = m.folder
            m.attachedDisks = try src.attachedDisks.map { d in
                guard let inside = src.ownFile(d.url), fm.fileExists(atPath: d.path) else { return d }
                let copy = folder.appendingPathComponent(inside)
                try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: d.url, to: copy)
                var d = d
                d.path = copy.path
                return d
            }
            try encoder.encode(m).write(to: file(m.id), options: .atomic)
        } catch {
            try? fm.removeItem(at: m.folder)
            throw error
        }
        return m
    }

    /// The library has checked that this machine is off. Its settings
    /// may still be cached if it was the last machine selected.
    static func delete(_ id: String) throws {
        guard kept else { return }
        try remove(id, in: root) { volume in
            do { try DiskLock.forget(volume) } catch {
                Ask.failed("Disk deleted, but its saved key remains in Keychain", error)
            }
        }
        if cached?.id == id { cached = nil }
        if UserDefaults.standard.string(forKey: "machine") == id {
            UserDefaults.standard.removeObject(forKey: "machine")
        }
    }

    /// APFS copies share their LUKS UUID and both key slots. If a
    /// sibling's metadata is unreadable, keep the key to avoid lockout.
    static func remove(_ id: String, in directory: URL, forget: (String) -> Void) throws {
        func metadata(_ folder: URL) -> Machine? {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("machine.json")) else { return nil }
            return try? decoder.decode(Machine.self, from: data)
        }
        let folder = directory.appendingPathComponent(id)
        let volume = metadata(folder)?.encryptedVolume
        try fm.removeItem(at: folder)
        guard let volume, let uuid = UUID(uuidString: volume),
              let siblings = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for sibling in siblings {
            if let copy = metadata(sibling) {
                if copy.encryptedVolume.flatMap(UUID.init(uuidString:)) == uuid { return }
            } else if fm.fileExists(atPath: sibling.appendingPathComponent("disk.img").path) {
                return
            }
        }
        forget(volume)
    }

    /// An install from before machines: its disk and its settings become
    /// the first machine's.
    private static func adopt() {
        let old = Bundled.support.appendingPathComponent("disk.img")
        guard fm.fileExists(atPath: old.path), all.isEmpty else { return }
        let d = UserDefaults.standard
        var m = Machine(id: "linux", name: "Linux")
        m.cpus = d.integer(forKey: "cpus")
        m.memoryMiB = d.integer(forKey: "memoryMiB")
        m.diskGiB = d.integer(forKey: "diskGiB")
        if let data = d.data(forKey: "shares") {
            m.shares = (try? JSONDecoder().decode([SharedFolder].self, from: data)) ?? []
        }
        if let made = (try? fm.attributesOfItem(atPath: old.path))?[.creationDate] as? Date { m.created = made }
        do {
            try fm.createDirectory(at: m.folder, withIntermediateDirectories: true)
            try fm.moveItem(at: old, to: m.disk)
            save(m)
            NSLog("Underlay: the disk is now the machine \"Linux\"'s, at %@", m.disk.path)
        } catch {
            NSLog("Underlay: the earlier disk was not taken over: %@", error.localizedDescription)
        }
    }
}

/// A machine's whole disk as it was, to go back to: a copy beside the
/// disk, which APFS makes in a moment and which takes no room until the
/// two differ. Taken and restored while the machine is off.
struct DiskSnapshot: Identifiable, Equatable {
    let url: URL
    let name: String
    let date: Date

    var id: String { url.lastPathComponent }
}

extension Machine {
    private var snapshotFolder: URL { folder.appendingPathComponent("snapshots") }

    var snapshots: [DiskSnapshot] {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: snapshotFolder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "img" }.compactMap { url in
            guard let at = TimeInterval(url.deletingPathExtension().lastPathComponent) else { return nil }
            let name = (try? String(contentsOf: url.deletingPathExtension().appendingPathExtension("txt"), encoding: .utf8)) ?? ""
            return DiskSnapshot(url: url, name: name.isEmpty ? "Snapshot" : name, date: Date(timeIntervalSince1970: at))
        }.sorted { $0.date > $1.date }
    }

    func takeSnapshot(named name: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: snapshotFolder, withIntermediateDirectories: true)
        let base = snapshotFolder.appendingPathComponent(String(Int(Date().timeIntervalSince1970)))
        try fm.copyItem(at: disk, to: base.appendingPathExtension("img"))
        try name.trimmingCharacters(in: .whitespacesAndNewlines).write(to: base.appendingPathExtension("txt"), atomically: true, encoding: .utf8)
    }

    /// The disk becomes the snapshot's; what it was is gone.
    func restore(_ snapshot: DiskSnapshot) throws {
        let fm = FileManager.default
        let next = disk.appendingPathExtension("restoring")
        try? fm.removeItem(at: next)
        try fm.copyItem(at: snapshot.url, to: next)
        _ = try fm.replaceItemAt(disk, withItemAt: next)
    }

    func delete(_ snapshot: DiskSnapshot) {
        try? FileManager.default.removeItem(at: snapshot.url)
        try? FileManager.default.removeItem(at: snapshot.url.deletingPathExtension().appendingPathExtension("txt"))
    }
}
