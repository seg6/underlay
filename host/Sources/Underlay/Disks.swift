// Disk images a machine has besides its own disk.img: Linux sees each as
// another virtio block device, /dev/vdb onwards, and by a name that does
// not change when others come and go, /dev/disk/by-id/virtio-NAME. Either
// one made here (an empty qcow2 image) or one already on the Mac (qcow2 or
// raw). Nothing in the guest mounts them: partition, format and mount them
// there.
//
// The format is settled once, when the image is made or chosen, and never
// probed again: a guest can write anything into a raw image, a qcow2
// header naming one of the Mac's files included (see krun_add_disk2's
// security note). For the same reason a qcow2 image that names another
// file (a backing file, an external data file) is refused.
import Foundation

struct AttachedDisk: Codable, Equatable, Identifiable {
    enum Format: String, Codable { case qcow2, raw }

    var path: String
    /// The device's serial in the guest: /dev/disk/by-id/virtio-NAME.
    var name: String
    var format: Format
    var readOnly: Bool

    var id: String { path }
    var url: URL { URL(fileURLWithPath: path) }
    var exists: Bool { FileManager.default.fileExists(atPath: path) }
    var guestPath: String { "/dev/disk/by-id/virtio-\(name)" }

    /// virtio-blk serials are 20 bytes; the kernel reads no more.
    static let maxName = 20
    /// Besides the machine's own disk.
    static let limit = 8

    /// A serial from the image's file name: what a path takes without
    /// quoting, at most 20 bytes, not "root" (the machine's own disk) and
    /// not one of `taken`.
    static func name(for path: String, taken: [String]) -> String {
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        var base = String(stem.unicodeScalars.map { s -> Character in
            let ok = ("a"..."z").contains(s) || ("A"..."Z").contains(s) || ("0"..."9").contains(s) || s == "-" || s == "_"
            return ok ? Character(s) : "-"
        }.prefix(maxName))
        base = base.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if base.isEmpty { base = "disk" }
        let reserved = taken + ["root"]
        var name = base
        var n = 2
        while reserved.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            let suffix = "-\(n)"
            name = String(base.prefix(maxName - suffix.count)) + suffix
            n += 1
        }
        return name
    }

    /// underlayd's argument for it.
    var argument: [String] {
        [readOnly ? "--data-disk-ro" : "--data-disk", "\(name)=\(format.rawValue):\(path)"]
    }
}

enum DiskImage {
    struct Info: Equatable {
        var format: AttachedDisk.Format
        /// The size Linux sees.
        var bytes: UInt64
    }

    enum Problem: LocalizedError {
        case unreadable
        case backingFile
        case externalData
        case encrypted
        case corrupt
        case unsupportedVersion(UInt32)
        case otherFormat(String)

        var errorDescription: String? {
            switch self {
            case .unreadable: "The file can’t be read as a disk image."
            case .backingFile: "This qcow2 image depends on a backing file. Choose a standalone image, or convert it with “qemu-img convert -O qcow2”."
            case .externalData: "This qcow2 image keeps its data in another file. Choose a standalone image."
            case .encrypted: "Encrypted qcow2 images aren’t supported. Encrypt the disk inside Linux instead."
            case .corrupt: "This qcow2 image is marked as corrupt. Repair it with “qemu-img check -r all” first."
            case .unsupportedVersion(let v): "qcow2 version \(v) isn’t supported."
            case .otherFormat(let name): "This is a \(name) image. Convert it to qcow2 with “qemu-img convert -O qcow2” first."
            }
        }
    }

    static let qcow2Magic: [UInt8] = [0x51, 0x46, 0x49, 0xfb] // "QFI\xfb"
    /// 64 KiB clusters, as qemu-img makes by default.
    static let clusterBits: UInt32 = 16
    static let headerLength: UInt32 = 104

    /// What an image the user chose is, or why it can't be attached.
    static func inspect(_ url: URL) throws -> Info {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw Problem.unreadable }
        defer { try? handle.close() }
        let length = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: 0)
        let head = [UInt8]((try? handle.read(upToCount: Int(headerLength))) ?? Data())
        guard head.count >= 4, Array(head[0..<4]) == qcow2Magic else {
            if head.starts(with: Array("KDMV".utf8)) { throw Problem.otherFormat("VMDK") }
            if head.starts(with: Array("vhdxfile".utf8)) { throw Problem.otherFormat("VHDX") }
            if head.count >= 68, be32(head, 64) == 0xbeda107f { throw Problem.otherFormat("VDI") }
            guard length > 0, length % 512 == 0 else { throw Problem.unreadable }
            return Info(format: .raw, bytes: length)
        }
        guard head.count >= 72 else { throw Problem.unreadable }
        let version = be32(head, 4)
        guard version == 2 || version == 3 else { throw Problem.unsupportedVersion(version) }
        guard be64(head, 8) == 0 else { throw Problem.backingFile }
        guard be32(head, 32) == 0 else { throw Problem.encrypted }
        if version == 3 {
            guard head.count >= 80 else { throw Problem.unreadable }
            let incompatible = be64(head, 72)
            if incompatible & 0b10 != 0 { throw Problem.corrupt }
            if incompatible & 0b100 != 0 { throw Problem.externalData }
        }
        return Info(format: .qcow2, bytes: be64(head, 24))
    }

    /// Writes an empty qcow2 (version 3) image of `bytes` at `url`: a
    /// header, a refcount table and block, and an L1 table, every entry
    /// of which is unallocated. It is a few clusters on the Mac and grows
    /// as Linux writes.
    static func createQcow2(at url: URL, bytes: UInt64) throws {
        try qcow2(bytes: bytes).write(to: url, options: .withoutOverwriting)
    }

    static func qcow2(bytes: UInt64) -> Data {
        let cluster = UInt64(1) << clusterBits
        // Each L2 table maps cluster/8 clusters.
        let perL1 = cluster * (cluster / 8)
        let l1Entries = max(1, (bytes + perL1 - 1) / perL1)
        let l1Clusters = (l1Entries * 8 + cluster - 1) / cluster
        // Header, refcount table, refcount block, then the L1 table.
        let refTable = cluster, refBlock = 2 * cluster, l1 = 3 * cluster
        let used = 3 + l1Clusters
        // 16-bit refcounts: one block counts cluster/2 clusters, well past
        // the few the image starts with.
        precondition(used <= cluster / 2)

        var data = Data(count: Int(used * cluster))
        func put32(_ v: UInt32, _ at: Int) { withUnsafeBytes(of: v.bigEndian) { data.replaceSubrange(at..<at + 4, with: $0) } }
        func put64(_ v: UInt64, _ at: Int) { withUnsafeBytes(of: v.bigEndian) { data.replaceSubrange(at..<at + 8, with: $0) } }
        data.replaceSubrange(0..<4, with: qcow2Magic)
        put32(3, 4)                   // version
        put64(0, 8)                   // backing file offset
        put32(0, 16)                  // backing file size
        put32(clusterBits, 20)
        put64(bytes, 24)              // size
        put32(0, 32)                  // no encryption
        put32(UInt32(l1Entries), 36)  // L1 size
        put64(l1, 40)                 // L1 table offset
        put64(refTable, 48)           // refcount table offset
        put32(1, 56)                  // refcount table clusters
        put32(0, 60)                  // snapshots
        put64(0, 64)                  // snapshots offset
        put64(0, 72)                  // incompatible features
        put64(0, 80)                  // compatible features
        put64(0, 88)                  // autoclear features
        put32(4, 96)                  // refcount order: 16 bits
        put32(headerLength, 100)
        // The header extension area holds only its end marker, zeros.
        put64(refBlock, Int(refTable))
        for c in 0..<used {
            data[Int(refBlock + c * 2) + 1] = 1
        }
        return data
    }

    private static func be32(_ b: [UInt8], _ at: Int) -> UInt32 {
        b[at..<at + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func be64(_ b: [UInt8], _ at: Int) -> UInt64 {
        b[at..<at + 8].reduce(0) { $0 << 8 | UInt64($1) }
    }
}
