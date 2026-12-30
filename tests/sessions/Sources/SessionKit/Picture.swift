import CoreGraphics

/// A point on the window's picture (0...1, top-left origin) as the touch the app sends: over the surface as published,
/// which the window shows turned clockwise by `turns` quarters (PanelCapture.quarterTurns).
public func touchPoint(shown u: Double, _ v: Double, turns: Int) -> (Double, Double) {
    switch turns {
    case 1: (v, 1 - u)
    case 2: (1 - u, 1 - v)
    case 3: (1 - v, u)
    default: (u, v)
    }
}

/// A picture small enough to compare at every look: whether the screen changed, and where.
public struct Picture: Sendable {
    static let side = 64
    /// The picture's own size.
    public let width: Int, height: Int
    private let cells: [UInt8]

    public init?(_ image: CGImage) {
        let side = Self.side
        var cells = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = cells.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress,
                    width: side,
                    height: side,
                    bitsPerComponent: 8,
                    bytesPerRow: side * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                )
            else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }
        (width, height) = (image.width, image.height)
        self.cells = cells
    }

    /// The share of cells in `rows` (0...1 from the top) that differ from `other`'s by more than `tolerance` levels in
    /// any color. The status bar is left out by default: its clock and signal change on their own.
    public func changed(from other: Picture, rows: ClosedRange<Double> = 0.06...1, tolerance: Int = 24) -> Double {
        let side = Self.side
        let band = Int(rows.lowerBound * Double(side))..<Int((rows.upperBound * Double(side)).rounded())
        var differing = 0
        for y in band {
            for x in 0..<side {
                let i = (y * side + x) * 4
                if (0..<3).contains(where: { abs(Int(cells[i + $0]) - Int(other.cells[i + $0])) > tolerance }) {
                    differing += 1
                }
            }
        }
        return Double(differing) / Double(max(1, band.count * side))
    }

    /// Its mean level, 0...1.
    public var brightness: Double {
        let sum = stride(from: 0, to: cells.count, by: 4).reduce(0) { total, i in
            total + (0..<3).reduce(0) { $0 + Int(cells[i + $1]) }
        }
        return Double(sum) / Double(Self.side * Self.side * 3 * 255)
    }
}
