import CoreGraphics
import Foundation
import SailCore

extension TextVision {
    /// Groups of similarly sized controls can hide duplicates when one of their
    /// captions is dropped by whole-screen OCR. Normalize only their interiors
    /// to a separate, compact contact sheet. Alternate readings require review.
    public static func crosscheckRows(_ initial: [WordBox], image: CGImage) throws -> [WordBox] {
        try crosscheckRows(initial, image: image, layout: rowLayout(image))
    }

    struct RowLayout: Sendable {
        let peers: [Patch]
        let columns: Int
    }

    static func rowLayout(_ image: CGImage) throws -> RowLayout? {
        try Task.checkCancellation()
        guard image.width >= 580, image.height >= 280 else { return nil }
        let aspect = Double(image.width) / Double(image.height)
        func grouped(_ outlines: [Patch], aligned: Bool) -> [Patch] {
            let regions = outlines.filter { box in
                (0.055...0.52).contains(box.w) && (0.024...0.18).contains(box.h)
                    && (2.25...7.8).contains(box.w * aspect / box.h)
            }
            guard (4...64).contains(regions.count) else { return [] }
            return regions.filter { cell in
                let family = regions.filter { other in
                    abs(other.w - cell.w) < cell.w * 0.09 && abs(other.h - cell.h) < cell.h * 0.13
                }
                guard family.count >= 4 else { return false }
                if !aligned { return true }
                let column = family.contains {
                    abs($0.center.x-cell.center.x) < cell.w * 0.04 && abs($0.center.y-cell.center.y) > cell.h
                }
                let row = family.contains {
                    abs($0.center.y-cell.center.y) < cell.h * 0.08 && abs($0.center.x-cell.center.x) > cell.w
                }
                return column && row
            }
        }
        guard let plane = Luma(image: image, maxSide: 1536) else { return nil }
        try Task.checkCancellation()
        var peers = grouped(coalesce(plane.outlines(limit: 160)), aligned: false)
        let rounded = peers.count < 4
        if rounded {
            try Task.checkCancellation()
            // Rounded frames can only suggest a crop in an aligned grid.
            // They never become direct targets for numeric keys or empty fields.
            peers = grouped(coalesce(plane.roundedControls()), aligned: true)
        }
        guard (4...24).contains(peers.count) else { return nil }
        // A single long strip of many cells can lead to upside-down
        // observations. Limit the aspect ratio for this extra grid pass.
        return RowLayout(peers: peers, columns: rounded ? 2 : 1)
    }

    static func crosscheckRows(_ initial: [WordBox], image: CGImage, layout: RowLayout?) throws -> [WordBox] {
        try Task.checkCancellation()
        guard let layout else { return initial }
        let peers = layout.peers
        let columns = layout.columns
        let tile = 352
        let width = tile * columns
        let step = 110
        let height = ((peers.count + columns - 1) / columns) * step
        guard
            let ctx = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return initial }
        ctx.interpolationQuality = .high
        ctx.setFillColor(gray: 0.92, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        var slots = [(source: Patch, drawn: CGRect)]()
        for (i, box) in peers.enumerated() {
            try Task.checkCancellation()
            let center = Patch(around: box.center, width: box.w * 0.91, height: box.h * 0.80)
            guard let part = image.part(center) else { return initial }
            let zoom = min(78.0 / Double(part.height), 320.0 / Double(part.width))
            let w = Int((Double(part.width) * zoom).rounded())
            let h = Int((Double(part.height) * zoom).rounded())
            let body = CGRect(
                x: (i % columns) * tile + (tile - w) / 2, y: (i / columns) * step + (step - h) / 2, width: w, height: h)
            ctx.draw(
                part, in: CGRect(x: body.minX, y: Double(height) - body.maxY, width: body.width, height: body.height))
            slots.append((center, body))
        }
        guard let strip = ctx.makeImage() else { return initial }
        let candidates = try readSingle(strip, pass: .contextual)
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        var result = initial
        for (i, slot) in slots.enumerated() {
            let matches = candidates.filter { slot.drawn.contains($0.area.center.inRect(canvas)) }
            guard let word = joinRow(matches), word.text.count <= 20 else { continue }
            let inside = result.indices.filter { peers[i].contains(result[$0].area.center) }
            if inside.count > 1 {
                let pieces = inside.map { result[$0] }
                guard let joined = joinRow(pieces), joined.text.normalized == word.text.normalized else { continue }
                for position in inside { result[position].requiresReview = true }
                result.append(WordBox(joined.text, joined.area, requiresReview: true))
                continue
            }
            let area = word.area.rect(in: canvas).intersection(slot.drawn)
            guard !area.isNull, !area.isEmpty else { continue }
            var source = slot.source.projecting(
                Patch(
                    (area.minX - slot.drawn.minX) / slot.drawn.width,
                    (area.minY - slot.drawn.minY) / slot.drawn.height,
                    area.width / slot.drawn.width, area.height / slot.drawn.height))
            if let prior = inside.first {
                if result[prior].text.normalized == word.text.normalized { continue }
                result[prior].requiresReview = true
                source = result[prior].area
            }
            result.append(WordBox(word.text, source, requiresReview: true))
        }
        return result
    }

    /// Join fragments only inside an independently detected control, and only on
    /// a single baseline. This is never used to join arbitrary lines of screen text.
    static func joinRow(_ words: [WordBox]) -> WordBox? {
        guard (1...4).contains(words.count) else { return nil }
        let row = words.sorted { $0.area.x < $1.area.x }
        guard var hit = row.first else { return nil }
        for next in row.dropFirst() {
            let a = hit.area
            let b = next.area
            let gap = b.x - a.x - a.w
            guard abs(a.center.y - b.center.y) <= max(a.h, b.h) * 0.4,
                gap >= -min(a.w, b.w) * 0.20,
                gap <= max(a.w / Double(max(hit.text.count, 1)), b.w / Double(max(next.text.count, 1))) * 1.4
            else { return nil }
            let y = min(a.y, b.y)
            hit.area = Patch(a.x, y, b.x + b.w - a.x, max(a.y + a.h, b.y + b.h) - y)
            hit.text += next.text
            hit.requiresReview = true
        }
        return hit
    }
}

extension TextVision {
    /// A multi-item menu sometimes arrives as one line. Estimate bands only
    /// for cropping. The returned location must have its own exact second read.
    static func menuCandidates(_ term: String, words: [WordBox], image: CGImage) throws -> [Patch] {
        guard (2...12).contains(term.count) else { return [] }
        var hits = [Patch]()
        var remaining = 10
        for word in words where word.text.normalized.contains(term) && word.text.count < 70 {
            let labels = word.text.split(whereSeparator: \.isWhitespace).map { String($0).normalized }
            guard (2...9).contains(labels.count), labels.contains(term),
                !labels.contains(where: {
                    ["不", "勿", "取消", "拒绝", "禁止", "不要", "禁用", "not", "cancel", "never", "disable"].contains($0)
                }),
                labels.allSatisfy({ value in value.count <= 12 && value.allSatisfy({ $0.isLetter || $0.isNumber }) })
            else { continue }
            let widths = labels.map { label in
                label.reduce(0.0) { $0 + ($1.isASCII ? 0.6 : 1) }
            }
            for index in labels.indices where labels[index] == term {
                guard remaining > 0 else { return [] }
                var exact: Patch?
                for (spacing, scale, vertical) in [
                    (1.4, 1.32, 1.80), (0.65, 1.25, 2.10), (2.0, 1.62, 1.65), (1.0, 1.1, 1.3),
                ] {
                    try Task.checkCancellation()
                    remaining -= 1
                    let total = widths.reduce(0, +) + Double(widths.count - 1) * spacing
                    let x = widths.prefix(index).reduce(0, +) + Double(index) * spacing + widths[index] * 0.5
                    let center = word.area.projecting(Spot(x / total, 0.5))
                    let region = Patch(
                        around: center, width: word.area.w * widths[index] * scale / total,
                        height: word.area.h * vertical)
                    guard let picture = enlarge(image, area: region, factor: 4) else { continue }
                    let read = try readSingle(picture)
                    if read.count == 1, let item = read.first, item.text.normalized == term {
                        let box = region.projecting(item.area)
                        guard box.valid, word.area.contains(box.center) else { continue }
                        exact = box
                        break
                    }
                    if remaining <= 0 { return [] }
                }
                guard let exact else { return [] }
                hits.append(exact)
            }
        }
        return hits
    }
}
