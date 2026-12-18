import Foundation
import Testing
@testable import Underlay

private func scratch() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// qemu-img, where the Mac has it, as a second opinion on the images.
private let qemuImg = ["/opt/homebrew/bin/qemu-img", "/usr/local/bin/qemu-img",
                       NSHomeDirectory() + "/.local/bin/qemu-img"].first { FileManager.default.isExecutableFile(atPath: $0) }

private func run(_ tool: String, _ args: [String]) throws -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = out
    try p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

@Test(arguments: [UInt64(1) << 30, UInt64(64) << 30, UInt64(16384) << 30, UInt64(1) << 20 + 512])
func newQcow2ImagesAreSmallAndReadBack(bytes: UInt64) throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("data.qcow2")
    try DiskImage.createQcow2(at: url, bytes: bytes)
    #expect(try DiskImage.inspect(url) == DiskImage.Info(format: .qcow2, bytes: bytes))
    let length = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! UInt64
    // Header, refcounts and the L1 table: 4 clusters up to 4 TiB, 7 at 16.
    #expect(length <= 7 << 16)
    // Never over a file that is there.
    #expect(throws: Error.self) { try DiskImage.createQcow2(at: url, bytes: bytes) }

    if let qemuImg {
        let (checked, report) = try run(qemuImg, ["check", "-f", "qcow2", url.path])
        #expect(checked == 0, "\(report)")
        let (status, json) = try run(qemuImg, ["info", "-f", "qcow2", "--output=json", url.path])
        #expect(status == 0)
        let info = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        #expect((info?["virtual-size"] as? NSNumber)?.uint64Value == bytes)
    }
}

@Test func writesToANewQcow2ImageAreKept() throws {
    guard let qemuIo = qemuImg.map({ ($0 as NSString).deletingLastPathComponent + "/qemu-io" }),
          FileManager.default.isExecutableFile(atPath: qemuIo) else { return }
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("data.qcow2")
    try DiskImage.createQcow2(at: url, bytes: 2 << 30)
    #expect(try run(qemuIo, ["-f", "qcow2", "-c", "write -P 0x5a 1536M 1M", url.path]).0 == 0)
    let (read, out) = try run(qemuIo, ["-f", "qcow2", "-c", "read -P 0x5a 1536M 1M", url.path])
    #expect(read == 0 && !out.contains("Pattern verification failed"), "\(out)")
    #expect(try run(qemuImg!, ["check", "-f", "qcow2", url.path]).0 == 0)
}

@Test func onlyStandaloneImagesAttach() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    func image(_ name: String, _ change: (inout Data) -> Void) throws -> URL {
        var data = DiskImage.qcow2(bytes: 8 << 30)
        change(&data)
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }
    func set64(_ d: inout Data, _ at: Int, _ v: UInt64) {
        withUnsafeBytes(of: v.bigEndian) { d.replaceSubrange(at..<at + 8, with: $0) }
    }
    let backed = try image("backed.qcow2") { set64(&$0, 8, 512); $0[19] = 4 }
    #expect(throws: DiskImage.Problem.self) { try DiskImage.inspect(backed) }
    let external = try image("external.qcow2") { set64(&$0, 72, 0b100) }
    #expect(throws: DiskImage.Problem.self) { try DiskImage.inspect(external) }
    let encrypted = try image("encrypted.qcow2") { $0[35] = 2 }
    #expect(throws: DiskImage.Problem.self) { try DiskImage.inspect(encrypted) }

    let raw = dir.appendingPathComponent("raw.img")
    try Data(count: 1 << 20).write(to: raw)
    #expect(try DiskImage.inspect(raw) == DiskImage.Info(format: .raw, bytes: 1 << 20))
    let vmdk = dir.appendingPathComponent("disk.vmdk")
    try (Data("KDMV".utf8) + Data(count: 508)).write(to: vmdk)
    #expect(throws: DiskImage.Problem.self) { try DiskImage.inspect(vmdk) }
    let text = dir.appendingPathComponent("notes.txt")
    try Data("hello".utf8).write(to: text)
    #expect(throws: DiskImage.Problem.self) { try DiskImage.inspect(text) }
}

@Test func diskNamesAreSerialsLinuxCanUse() {
    #expect(AttachedDisk.name(for: "/x/Data Disk.qcow2", taken: []) == "Data-Disk")
    #expect(AttachedDisk.name(for: "/x/root.img", taken: []) == "root-2")
    #expect(AttachedDisk.name(for: "/x/data.qcow2", taken: ["data", "DATA-2"]) == "data-3")
    #expect(AttachedDisk.name(for: "/x/ü.qcow2", taken: []) == "disk")
    let long = AttachedDisk.name(for: "/x/abcdefghijklmnopqrstuvwxyz.qcow2", taken: ["abcdefghijklmnopqrst"])
    #expect(long == "abcdefghijklmnopqr-2")
    let disk = AttachedDisk(path: "/Volumes/A B/x=y:z.qcow2", name: "data", format: .qcow2, readOnly: true)
    #expect(disk.argument == ["--data-disk-ro", "data=qcow2:/Volumes/A B/x=y:z.qcow2"])
    #expect(disk.guestPath == "/dev/disk/by-id/virtio-data")
}

@Test func machinesWithoutDisksStillLoad() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("machine.json")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(Machine(id: "a", name: "Arch")).write(to: file)
    #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("disks"))
    let disk = AttachedDisk(path: "/tmp/data.qcow2", name: "data", format: .qcow2, readOnly: false)
    let edited = try Machines.editFile(file, id: "a") { $0.attachedDisks = [disk] }
    #expect(edited.attachedDisks == [disk])
    let cleared = try Machines.editFile(file, id: "a") { $0.attachedDisks = [] }
    #expect(cleared.disks == nil)
}

@Test func ownDisksAreInsideTheMachineFolder() {
    let m = Machine(id: "arch", name: "Arch")
    #expect(m.ownFile(m.diskFolder.appendingPathComponent("data.qcow2")) == "disks/data.qcow2")
    #expect(m.ownFile(URL(fileURLWithPath: m.folder.path + "-2/disks/data.qcow2")) == nil)
    #expect(m.ownFile(URL(fileURLWithPath: "/Volumes/Data/data.qcow2")) == nil)
}

@MainActor @Test func attachingADiskWaitsForARestart() {
    let model = SettingsModel()
    var started = model.machine
    model.booted = started
    #expect(!model.needsRestart)
    started.disks.append(AttachedDisk(path: "/tmp/data.qcow2", name: "data", format: .qcow2, readOnly: false))
    model.booted = started
    #expect(model.pendingSections == [LibraryModel.Tab.resources.title])
}
