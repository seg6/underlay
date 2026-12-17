import AppKit
import IOSurface
import Testing
@testable import Underlay

@Test @MainActor func coveredScanoutDefersLayersAndReplaysLatestCompleteSurface() throws {
    let capture = PointerCapture(trackpad: nil, mouse: MouseInput { _ in }, mouseMac: MouseInput { _ in })
    let view = ScreenView(frame: .zero, input: InputTranslator(scanout: 0) { _, _ in }, capture: capture)
    var reports = [Data]()
    let pacer = Pacer(scanout: 0, view: view) { reports.append($0) }
    defer { pacer.stop() }
    let ring = try (0..<4).map { _ in
        try #require(IOSurface(properties: [.width: 512, .height: 512, .bytesPerElement: 4, .pixelFormat: 0x42475241]))
    }
    let tiles = view.tiles
    tiles.configure(width: 512, height: 512)
    let base = try #require(tiles.layer.sublayers?.first)
    let damage = CGRect(x: 0, y: 0, width: 10, height: 10)
    #expect(tiles.show(ring, index: 0, damage: damage))
    #expect(tiles.show(ring, index: 1, damage: damage))
    #expect(tiles.layer.sublayers?.count == 2)
    let times = Stutter.Times(released: 0, why: 0, flush: 1, received: 2, applied: 3)
    pacer.applied(generation: 1, index: 1, seq: 2, times: times)
    pacer.setVisible(false, on: view)
    // An in-flight frame can reach the pacer after the visibility change.
    pacer.applied(generation: 1, index: 2, seq: 3, times: times)
    pacer.reportFrame(vsync: 4, period: 8_333_333)
    #expect(reports.isEmpty)
    let presented = (0..<1200).filter { tiles.show(ring, index: 2 + $0 % 2, damage: damage) }
    #expect(presented.isEmpty)
    #expect(base.contents as? IOSurface === ring[0])
    #expect(tiles.layer.sublayers?.count == 2)
    pacer.setVisible(true, on: view)
    #expect(base.contents as? IOSurface === ring[3])
    #expect(tiles.layer.sublayers?.count == 1)
    #expect(tiles.show(ring, index: 0, damage: damage))
    pacer.applied(generation: 1, index: 0, seq: 1204, times: times)
    pacer.reportFrame(vsync: 5, period: 8_333_333)
    #expect(reports.count == 1)
}

@Test @MainActor func hiddenPreviewFollowsReplacedRingAndNeverReplaysPreviousBoot() throws {
    let tiles = Tiles()
    let surface = try #require(IOSurface(properties: [.width: 16, .height: 16, .bytesPerElement: 4, .pixelFormat: 0x42475241]))
    tiles.setVisible(false)
    tiles.configure(width: 16, height: 16)
    #expect(!tiles.show([surface], index: 0, damage: .zero))
    #expect(tiles.layer.sublayers?.first?.contents == nil)
    #expect(tiles.composite() != nil)
    tiles.configure(width: 16, height: 16)
    tiles.setVisible(true)
    #expect(tiles.layer.sublayers?.first?.contents == nil)
    #expect(tiles.composite() == nil)
}
