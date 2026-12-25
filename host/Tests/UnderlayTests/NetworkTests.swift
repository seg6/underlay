import Foundation
import Testing
@testable import Underlay

@Test func bridgeDiscoveryChecksTheInterfaceAndSocketType() throws {
    let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data().write(to: dir.appendingPathComponent("socket_vmnet.bridged.en3"))
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    defer { close(fd) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let path = dir.appendingPathComponent("socket_vmnet.bridged.en4").path
    withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
    let status = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    #expect(status == 0)
    #expect(LAN.interfaces(in: dir.path) == ["en4": path])
}

@Test func oldBridgeSettingsDecodeWithoutSelectingTheBundledBridge() throws {
    let old = Data(#"{"id":"test","name":"Linux","cpus":0,"memoryMiB":0,"diskGiB":0,"bridgeInterface":"en0","shares":[],"created":0}"#.utf8)
    let machine = try JSONDecoder().decode(Machine.self, from: old)
    #expect(machine.bridgeInterface == "en0")
    #expect(machine.nativeBridgeInterface == nil)
    var changed = machine
    changed.bridgeInterface = nil
    changed.nativeBridgeInterface = "en1"
    let saved = try JSONEncoder().encode(changed)
    #expect(try JSONDecoder().decode(Machine.self, from: saved) == changed)
}

@MainActor @Test func changingBundledBridgeRequiresRestart() {
    let model = SettingsModel()
    model.booted = model.machine
    model.booted?.nativeBridgeInterface = "en9"
    #expect(model.pendingSections.contains("Resources"))
}

@Test func interfaceLabelsKeepReadableNamesAndIdentifiers() {
    let names = ["en0": "Wi-Fi", "en4": "Ethernet Adapter (en4)", "en5": "  "]
    #expect(LAN.label(for: "en0", names: names) == "Wi-Fi (en0)")
    #expect(LAN.label(for: "en4", names: names) == "Ethernet Adapter (en4)")
    #expect(LAN.label(for: "en5", names: names) == "en5")
    #expect(LAN.label(for: "en9", names: names) == "en9")
}
