import CoreGraphics

/// Wayland's active outputs in logical coordinates, with y down from the top
/// of the desktop. Each output is named Virtual-(scanout + 1) in Linux.
struct PointerLayout {
    private let outputs: [Int: CGRect]
    private let bounds: CGRect

    /// Repeated scanout, x, y, width, height fields; empty clears the layout.
    init?(_ fields: [String]) {
        guard fields.count >= 5, fields.count % 5 == 0 else { return nil }
        var outputs = [Int: CGRect]()
        var bounds = CGRect.null
        for i in stride(from: 0, to: fields.count, by: 5) {
            guard let scanout = Int(fields[i]), scanout >= 0, outputs[scanout] == nil,
                  let x = Int32(fields[i + 1]), let y = Int32(fields[i + 2]),
                  let w = Int32(fields[i + 3]), let h = Int32(fields[i + 4]), w > 0, h > 0 else { return nil }
            let rect = CGRect(x: Int(x), y: Int(y), width: Int(w), height: Int(h))
            outputs[scanout] = rect
            bounds = bounds.union(rect)
        }
        self.outputs = outputs
        self.bounds = bounds
    }

    func matches(_ scanouts: some Collection<Int>) -> Bool {
        outputs.count == scanouts.count && scanouts.allSatisfy { outputs[$0] != nil }
    }

    /// One output's logical rectangle.
    func rect(scanout: Int) -> CGRect? { outputs[scanout] }

    /// The output containing a logical point, with its local fraction.
    func locate(_ point: CGPoint) -> (scanout: Int, x: CGFloat, y: CGFloat)? {
        for (scanout, rect) in outputs where rect.contains(point) {
            return (scanout, (point.x - rect.minX) / rect.width, (point.y - rect.minY) / rect.height)
        }
        return nil
    }

    /// The fraction on one output becomes the fraction of the entire desktop.
    func fraction(scanout: Int, x: CGFloat, y: CGFloat) -> CGPoint? {
        guard let rect = outputs[scanout] else { return nil }
        // With neighbours, the far edge belongs to the next output.
        let inset: CGFloat = outputs.count > 1 ? 1 : 0
        let x = rect.minX + min(x * rect.width, rect.width - inset)
        let y = rect.minY + min(y * rect.height, rect.height - inset)
        return CGPoint(x: (x - bounds.minX) / bounds.width, y: (y - bounds.minY) / bounds.height)
    }
}
