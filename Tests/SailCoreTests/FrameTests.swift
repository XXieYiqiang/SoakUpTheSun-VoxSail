import Foundation
import Testing
@testable import SailCore

struct FrameTests {
    // Independent scalar reference includes pixels touched by the fractional crop.
    private func reference(_ old: Luma, _ now: Luma, _ area: Patch, _ threshold: Int) -> Double {
        let x0 = Int(floor(area.x * Double(old.width)))
        let x1 = min(old.width, Int(ceil((area.x + area.w) * Double(old.width))))
        let y0 = Int(floor(area.y * Double(old.height)))
        let y1 = min(old.height, Int(ceil((area.y + area.h) * Double(old.height))))
        var changed = 0
        for y in y0..<y1 {
            for x in x0..<x1 {
                let i = y * old.width + x
                if abs(Int(old.pixels[i]) - Int(now.pixels[i])) > threshold { changed += 1 }
            }
        }
        return Double(changed) / Double((x1 - x0) * (y1 - y0))
    }

    @Test(arguments: [1, 4, 15, 16, 31, 32, 33, 127, 448, 16384])
    func changedRowsMatchReference(_ width: Int) throws {
        let height = width == 16384 ? 3 : 13
        let pixels = (0..<(width * height)).map { UInt8(truncatingIfNeeded: $0 * 37) }
        let old = try #require(Luma(width: width, height: height, pixels: pixels))
        let areas = [Patch.full, Patch(0.13, 0.12, 0.61, 0.62), Patch(0.9, 0.94, 0.1, 0.06)]
        var next = pixels
        for i in pixels.indices where (i / width).isMultiple(of: 2) {
            next[i] ^= UInt8(truncatingIfNeeded: i * 29)
        }
        let now = try #require(Luma(width: width, height: height, pixels: next))
        for area in areas {
            for threshold in [Int.min, -1, 0, 1, 20, 127, 254, 255, Int.max] {
                let expected = reference(old, now, area, threshold)
                #expect(now.baselineDifference(from: old, area: area, threshold: threshold) == expected)
            }
        }
    }

    @Test func changesAtRowEdgesAndOutsideCrop() throws {
        let pixels = [UInt8](repeating: 100, count: 128)
        let base = try #require(Luma(width: 64, height: 2, pixels: pixels))
        #expect(base.difference(from: base) == 0)
        #expect(base.baselineDifference(from: base, threshold: -1) == 1)
        let area = Patch(0.25, 0.5, 0.5, 0.5)
        for i in [79, 80, 111, 112, 127] {
            var next = pixels
            next[i] = 121
            let changed = try #require(Luma(width: 64, height: 2, pixels: next))
            #expect(changed.difference(from: base) == 1.0 / 128)
            #expect(changed.difference(from: base, area: area) == ((80...111).contains(i) ? 1.0 / 32 : 0))
            #expect(changed.difference(from: base, threshold: 21) == 0)
        }
        let reshaped = try #require(Luma(width: 32, height: 4, pixels: pixels))
        #expect(reshaped.baselineDifference(from: base, threshold: 255) == 1)
        #expect(base.baselineDifference(from: base, area: Patch(-1, 0, 1, 1)) == 1)
    }
}
