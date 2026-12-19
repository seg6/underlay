import AppKit
import IOSurface
import Testing
@testable import Underlay

@Test @MainActor func reattachedCursorKeepsItsHotspotAndMoveTime() throws {
    let image = try #require(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
                                       bytesPerRow: 64, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
    let when = Date(timeIntervalSince1970: 123)
    let saved = ScanoutCursor(shape: (image, CGPoint(x: 4, y: 6)), position: (36, 14, when))
    let container = CALayer()
    container.bounds = CGRect(x: 0, y: 0, width: 200, height: 100)
    let overlay = CursorOverlay()
    container.addSublayer(overlay.layer)
    overlay.set(scanoutSize: CGSize(width: 400, height: 200))
    saved.restore(on: overlay)
    #expect(overlay.hotSpot() == CGPoint(x: 20, y: 90))
    #expect(overlay.pointerSample()?.point == CGPoint(x: 20, y: 90))
    overlay.set(image: nil)
    #expect(overlay.hotSpot() == nil)
    #expect(overlay.pointerSample()?.point == CGPoint(x: 20, y: 90))
    #expect(overlay.pointerSample()?.moved == when)
    // A cursor sprite may overlap the next scanout; its hotspot still maps.
    overlay.move(x: 396, y: 14)
    #expect(overlay.pointerSample()?.point == CGPoint(x: 200, y: 90))
    overlay.move(x: -8, y: 14)
    #expect(overlay.pointerSample()?.point == CGPoint(x: -2, y: 90))
    overlay.move(x: -4, y: 14)
    #expect(overlay.pointerSample()?.point == CGPoint(x: 0, y: 90))
    overlay.clear()
    #expect(overlay.pointerSample() == nil)
}

@Test @MainActor func scaledExternalCursorReturnsAtItsHotspot() throws {
    // Plasma at 225% uses a 72px Breeze sprite on a 128px plane.
    let image = try #require(CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8,
                                       bytesPerRow: 512, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
    #expect(Proto.cursorMax >= image.width)
    let container = CALayer()
    container.bounds = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    let overlay = CursorOverlay()
    container.addSublayer(overlay.layer)
    overlay.set(scanoutSize: CGSize(width: 5120, height: 2880))
    overlay.set(image: (image, CGPoint(x: 9, y: 9)))
    overlay.move(x: 2142, y: 1805)
    #expect(overlay.pointerSample()?.point == CGPoint(x: 1075.5, y: 533))
}

@Test @MainActor func detachedTilesDropPreviousRingEvenAtSameSize() throws {
    let tiles = Tiles()
    tiles.configure(width: 16, height: 16)
    let layer = try #require(tiles.layer.sublayers?.first)
    for replace in [true, false] {
        let surface = try #require(IOSurface(properties: [.width: 16, .height: 16, .bytesPerElement: 4]))
        tiles.show([surface], index: 0, damage: .zero)
        #expect(layer.contents != nil)
        if replace {
            tiles.configure(width: 16, height: 16)
        } else {
            tiles.clear()
        }
        #expect(layer.contents == nil)
        #expect(tiles.composite() == nil)
    }
}

@Test @MainActor func wholeFramesAndPartialUpdatesShareAtMostTwoSurfaces() throws {
    let width = 1056, height = 784
    let size = CGRect(x: 0, y: 0, width: width, height: height)
    let tiles = Tiles()
    tiles.configure(width: width, height: height)
    let ring = try (0..<4).map { _ in
        try #require(IOSurface(properties: [.width: width, .height: height, .bytesPerElement: 4,
                                           .pixelFormat: 0x42475241]))
    }
    func paint(_ index: Int, _ blocks: [CGRect]) {
        let surface = ring[index]
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        let base = surface.baseAddress.assumingMemoryBound(to: UInt32.self)
        for y in 0..<height {
            let row = base + y * surface.bytesPerRow / 4
            row.update(repeating: 0xff000000, count: width)
            for block in blocks where Int(block.minY)..<Int(block.maxY) ~= y {
                (row + Int(block.minX)).update(repeating: 0xffffffff, count: Int(block.width))
            }
        }
    }
    func check(_ expected: [CGPoint], _ layers: Int) throws {
        #expect(tiles.layer.sublayers?.count == layers)
        let image = try #require(tiles.composite())
        let data = try #require(image.dataProvider?.data)
        let bytes = try #require(CFDataGetBytePtr(data))
        for point in expected {
            let offset = Int(point.y) * image.bytesPerRow + Int(point.x) * 4
            #expect(bytes[offset] == 255)
        }
        #expect(bytes[0] == 0)
    }
    let a = CGRect(x: 1031, y: 775, width: 4, height: 6)
    let b = CGRect(x: 12, y: 10, width: 6, height: 4)
    paint(0, [])
    tiles.show(ring, index: 0, damage: size)
    try check([], 1)
    paint(1, [a])
    tiles.show(ring, index: 1, damage: a)
    try check([a.origin], 2)
    paint(2, [a, b])
    tiles.show(ring, index: 2, damage: b)
    try check([a.origin, b.origin], 3)
    let overlays = Array(tiles.layer.sublayers!.dropFirst())
    #expect(overlays.allSatisfy { $0.contents as? IOSurface === ring[2] })
    paint(3, [a, b])
    tiles.show(ring, index: 3, damage: .zero)
    try check([a.origin, b.origin], 3)
    #expect(overlays.allSatisfy { $0.contents as? IOSurface === ring[2] })
    paint(3, [])
    tiles.show(ring, index: 3, damage: size)
    try check([], 1)
    #expect(overlays.allSatisfy { $0.contents == nil && $0.superlayer == nil })
    tiles.show(ring, index: 2, damage: b)
    tiles.clear()
    #expect(tiles.layer.sublayers?.count == 1)
    #expect(tiles.layer.sublayers?.first?.contents == nil)
    #expect(tiles.composite() == nil)
}
