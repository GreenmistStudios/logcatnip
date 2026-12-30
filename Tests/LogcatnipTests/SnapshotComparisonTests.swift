import Testing
@testable import Logcatnip

/// What the screenshot comparison lets through: edges a pixel off, and nothing that adds, removes or moves more.
@Suite struct SnapshotComparisonTests {
    @Test func ignoresAnEdgeOnePixelOff() {
        #expect(bar(x: 20, width: 8).compare(with: bar(x: 21, width: 8)).passes)
        #expect(bar(x: 20, width: 8).compare(with: bar(x: 20, width: 9)).passes)
    }

    @Test func catchesAMoveOfOnePoint() {
        #expect(!bar(x: 20, width: 8).compare(with: bar(x: 22, width: 8)).passes)
    }

    @Test func catchesAThinLineThatComesOrGoes() {
        #expect(!bar(x: 20, width: 1).compare(with: bar(x: 20, width: 0)).passes)
        #expect(!bar(x: 20, width: 0).compare(with: bar(x: 20, width: 1)).passes)
    }

    /// A black bar on white.
    private func bar(x: Int, width: Int) -> Bitmap {
        let size = 60
        let pixels = (0..<size * size).flatMap { index -> [UInt8] in
            let value: UInt8 = (x..<x + width).contains(index % size) ? 0 : 255
            return [value, value, value, 255]
        }
        return Bitmap(width: size, height: size, pixels: pixels)
    }
}
