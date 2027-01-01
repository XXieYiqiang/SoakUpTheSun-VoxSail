import Foundation
import CoreGraphics

/// A short-lived index of distinctive rows, relative to one scroll receiver.
/// Keep only positions and process-local hashes. A row that occurs twice
/// (e.g. a rule or a repeating table background) cannot identify a position.
struct ScrollContent: Sendable {
    private let width, height: Int
    private let unique: [Int:Int]

    /// A vertical shift must stay an integer number of source rows. Scaling
    /// both axes makes the same label rasterize differently after every
    /// scroll on a high-density display. Bound the width, preserve every row.
    private static func rows(_ image: CGImage) -> Luma? {
        let width = min(image.width, 1024), height = image.height
        guard width > 0, (1...8192).contains(height) else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height)
        let painted = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data:buffer.baseAddress, width:width, height:height,
                      bitsPerComponent:8, bytesPerRow:width, space:CGColorSpaceCreateDeviceGray(),
                      bitmapInfo:CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in:CGRect(x:0,y:0,width:width,height:height))
            return true
        }
        return painted ? Luma(width:width, height:height, pixels:bytes) : nil
    }

    /// When AX has no scroll receiver, use the neighborhood under the
    /// pointer. A long vertical edge can separate two independent columns.
    /// Ignore the far side when evaluating motion.
    static func neighborhood(_ bounds: Patch, at point: Spot, sample: Luma?) -> Patch {
        guard bounds.valid, bounds.contains(point) else { return bounds }
        let top = max(bounds.y, point.y - bounds.h / 3)
        let bottom = min(bounds.y + bounds.h, point.y + bounds.h / 3)
        func limit(_ sign: Int) -> Double {
            let edge = sign < 0 ? bounds.x : bounds.x + bounds.w
            let direction = Double(sign)
            // On an undivided, unbound surface require evidence close to
            // the hit itself. Remote text alone cannot identify a column.
            let fallback = point.x + direction * min(bounds.w / 24,abs(edge - point.x))
            guard let image = sample, image.width >= 32, image.height >= 32 else { return fallback }
            let w = image.width, h = image.height
            let x = min(w - 1,Int(point.x * Double(w)))
            let lower = Int(top * Double(h)), upper = min(h, Int(bottom * Double(h)))
            let strideY = max(1,(upper - lower) / 48)
            let distance = Int(min(bounds.w / 2,abs(edge - point.x)) * Double(w))
            // Follow contiguous ink near the pointer. Do not bridge a gap
            // into remote content when there is no visible separator.
            let gap = max(2,Int(bounds.w * Double(w) / 24))
            var reach = 0
            for d in 0..<distance {
                let column = x + d * sign
                guard column + sign >= 0, column + sign < w else { break }
                var count = 0, seen = 0
                for y in stride(from:lower, to:upper, by:strideY) {
                    let i = y * w + column
                    if abs(Int(image.pixels[i]) - Int(image.pixels[i + sign])) > 9 { count += 1 }
                    seen += 1
                }
                if d <= reach + gap, count >= 2 { reach = d }
                if seen >= 12, count * 2 > seen {
                    return Double(sign < 0 ? column : column + 1) / Double(w)
                }
            }
            let extent = min(distance, reach + gap)
            return point.x + direction * Double(extent) / Double(w)
        }
        let left = max(bounds.x,limit(-1)), right = min(bounds.x+bounds.w,limit(1))
        return Patch(left, top, right - left, bottom - top)
    }

    init?(_ frame: Snapshot, pane: Patch) {
        guard pane.valid else { return nil }
        let raster: Luma
        let area: CGRect
        func interior(_ width: Int, _ height: Int) -> CGRect {
            let rect = pane.rect(in: CGRect(x: 0, y: 0, width: width, height: height))
            // Trim the border and the vertical scroll bar on either side.
            return rect.insetBy(dx: rect.width * 0.03, dy: rect.height * 0.015).integral
                .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        }
        if let image = frame.image {
            let bounds = interior(image.width, image.height)
            guard !bounds.isEmpty, let crop = image.cropping(to: bounds),
                  let plane = Self.rows(crop) else { return nil }
            raster = plane
            area = CGRect(x: 0, y: 0, width: plane.width, height: plane.height)
        } else if let sample = frame.sample {
            raster = sample
            area = interior(sample.width, sample.height)
        } else { return nil }
        guard area.width >= 16, area.height >= 24 else { return nil }
        let w = Int(area.width), h = Int(area.height)
        width = w
        height = h
        var rows = [Int:Int]()
        rows.reserveCapacity(h)
        raster.pixels.withUnsafeBytes { buffer in
            let start = Int(area.minY) * raster.width + Int(area.minX)
            for y in 0..<h {
                let base = start + y * raster.width
                let row = UnsafeRawBufferPointer(rebasing: buffer[base..<(base+w)])
                // Reject solid fills, borders and isolated vertical strokes.
                var contrast = 0
                for x in 1..<w {
                    contrast += min(24, abs(Int(row[x])-Int(row[x-1])))
                    if contrast >= 80 { break }
                }
                guard contrast >= 80 else { continue }
                var key = Hasher()
                key.combine(bytes: row)
                let id = key.finalize()
                rows[id] = rows[id] == nil ? y : -1
            }
        }
        unique = rows.filter { $0.value >= 0 }
    }

    private struct Support {
        var count = 0
        var low = Int.max
        var high = Int.min
        mutating func include(_ y: Int) {
            count += 1
            low = min(low,y)
            high = max(high,y)
        }
        func distributed(in height: Int) -> Bool {
            count >= 6 && high - low >= height / 6
        }
    }

    /// A real translation has a single signed displacement across separate
    /// parts of the pane. Allow a fixed header, but not a lone moving card.
    func displacement(to next: Self) -> Int? {
        guard width == next.width, height == next.height else { return nil }
        var votes = [Int:Support]()
        for (key,y) in unique {
            guard let newY = next.unique[key] else { continue }
            votes[newY-y, default: Support()].include(y)
        }
        let stationary = votes.removeValue(forKey: 0)?.count ?? 0
        guard let (shift,best) = votes.max(by: { $0.value.count < $1.value.count }),
              abs(shift) > max(1,min(6,height/100)), best.distributed(in: height),
              best.count * 2 > stationary,
              !votes.contains(where: { $0.key != shift && $0.value.count * 2 >= best.count }) else { return nil }
        return shift
    }

    /// A sparse list can occupy the same coarse cells for many pages.
    /// Reaching a previously seen layout still blocks a cycle, even with
    /// an unrelated hover change or updated selection elsewhere.
    func distinct(from prior: Self) -> Bool {
        guard width == prior.width, height == prior.height,
              min(unique.count,prior.unique.count) >= 6 else { return false }
        var common = Support()
        for (key,y) in unique where prior.unique[key] == y {
            common.include(y)
        }
        return !common.distributed(in: height) && common.count * 2 < min(unique.count,prior.unique.count)
    }
}
