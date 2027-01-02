import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Display bounds are always in global Quartz points. Pixel density is a property of the capture only.
public struct Monitor: Equatable, Sendable, Identifiable {
    public var id: UInt32
    public var label: String
    public var bounds: CGRect
    public init(id: UInt32, label: String, bounds: CGRect) {
        self.id = id
        self.label = label
        self.bounds = bounds
    }
    public func position(_ p: Spot) -> CGPoint {
        let raw = p.inRect(bounds)
        return CGPoint(
            x: min(bounds.maxX - 1, max(bounds.minX, raw.x)),
            y: min(bounds.maxY - 1, max(bounds.minY, raw.y)))
    }
    public func normalized(_ point: CGPoint) -> Spot {
        Spot((point.x - bounds.minX) / bounds.width, (point.y - bounds.minY) / bounds.height)
    }
    public static func best(in all: [Monitor], for window: CGRect?, pointer: CGPoint? = nil) -> Monitor? {
        if let rect = window, !rect.isNull, !rect.isEmpty {
            let scored = all.map { m -> (Monitor, Double) in
                let overlap = m.bounds.intersection(rect)
                return (m, overlap.isNull ? 0 : overlap.width * overlap.height)
            }
            if let winner = scored.max(by: { $0.1 < $1.1 }), winner.1 > 0 { return winner.0 }
        }
        if let p = pointer, let monitor = all.first(where: { $0.bounds.contains(p) }) { return monitor }
        return all.first
    }
}

/// In Quartz desktop points. Native windows report bounds or explicitly
/// mark them unavailable. Synthetic surfaces may omit them entirely.
public enum EditorArea: Equatable, Sendable {
    case simulated
    case unavailable
    case bounds(CGRect)

    package func containsDraft(_ text: String, on monitor: Monitor, words: [WordBox]) -> Bool {
        let target = text.trimmed
        guard !target.isEmpty else { return false }
        let inside: [WordBox]
        switch self {
        case .simulated: inside = words.filter { $0.text.trimmed == target }
        case .unavailable: return false
        case .bounds(let box):
            guard !box.isEmpty, !box.isInfinite,
                box.minX.isFinite, box.minY.isFinite, box.maxX.isFinite, box.maxY.isFinite,
                monitor.bounds.contains(box)
            else { return false }
            inside = words.filter {
                $0.area.valid && box.contains($0.area.center.inRect(monitor.bounds))
            }
            // Do not accept an unrelated header or a multi-line replacement
            // whose first line still matches. Allow tiny OCR box overhangs.
            guard let read = inside.first, box.insetBy(dx: -2, dy: -2).contains(read.area.rect(in: monitor.bounds))
            else { return false }
        }
        guard inside.count == 1, let one = inside.first, one.area.valid, !one.requiresReview else { return false }
        return one.text.trimmed == target
    }
}

public struct Focus: Equatable, Sendable {
    public var application: String
    public var bundle: String
    public var process: Int32
    public var window: UInt32
    /// Distinguish a newly launched process if a PID or a window number is recycled.
    public var launched: Date?
    public var field: String?
    public var secure: Bool
    /// A role hint only. Never read an editor's value or send its identifier.
    public var textFocus: Bool?
    public var editorArea: EditorArea
    // The process remains the activation witness. It is NOT necessarily
    // the recipient of a click on the desktop or Dock.
    public var isDesktop = false
    public init(
        application: String, bundle: String, process: Int32, window: UInt32,
        field: String? = nil, secure: Bool = false, textFocus: Bool? = nil,
        editorArea: EditorArea = .simulated, launched: Date? = nil
    ) {
        self.application = application
        self.bundle = bundle
        self.process = process
        self.window = window
        self.launched = launched
        self.field = field
        self.secure = secure
        self.textFocus = textFocus
        self.editorArea = editorArea
    }
    public func sameWindow(as old: Focus) -> Bool {
        old.isDesktop == isDesktop && old.process == process && old.bundle == bundle && old.window == window && old.launched == launched
    }
}

public enum CaptureNeed: Equatable, Sendable {
    case metadata, image, words
}

public struct Snapshot: @unchecked Sendable {
    public let monitor: Monitor
    public let monitors: [Monitor]
    public let focus: Focus
    /// Global window geometry is used only for local identity checks.
    public let windowBounds: CGRect?
    /// Local identity only, captured from the same window list as the focus.
    package var otherWindow: UInt32?
    /// Ephemeral equality witness for browser navigation. Never sent to a planner.
    package var browserTitleID: Int?
    /// Present only when the same AX window, field and end-of-entry caret
    /// were witnessed on both sides of this capture. Never sent to a model.
    package var editorWrite: UUID?
    package func confirmsWrite(_ version: UUID, from original: Focus) -> Bool {
        guard editorWrite == version, browserTitleID != nil, focus.sameWindow(as:original),
              focus.launched != nil, focus.window != 0, !focus.secure, !original.secure,
              !focus.isDesktop, focus.textFocus == true, original.textFocus == true,
              let field = focus.field, !field.isEmpty, original.field == field,
              case .bounds(let area) = focus.editorArea, !area.isEmpty,
              let windowBounds, windowBounds.contains(area), monitor.bounds.contains(area)
        else { return false }
        return true
    }
    package var verifiedTabSet: BrowserTabRoster?
    // Per-observation proof. A plain OCR or metadata snapshot cannot carry
    // over a short-fragment decision from a previous capture.
    var shortFieldVerified = false
    var shortRangeVerified = false
    static let horizontalReadings: Set<String> = ["-", "—", "－", "–", "−"]
    func confirmsEnteredText(_ entered: String) -> Bool {
        if shortRangeVerified, shortFieldVerified, let alternateReading {
            guard entered == "一", Self.horizontalReadings.contains(alternateReading) else { return false }
            return focus.editorArea.containsDraft(alternateReading, on: monitor, words: words)
        }
        return focus.editorArea.containsDraft(entered, on: monitor, words: words)
    }
    // Available only during the current, mandatory review. Never used to
    // fill a field or guide another recognition attempt.
    var alternateReading: String?
    public let image: CGImage?
    public let sample: Luma?
    public let words: [WordBox]
    public let mouse: Spot?
    public let taken: Date
    // Wall time can be identical for two distinct metadata reads. Only
    // a fresh capture gets a monotonic stamp. A supplied date, a copy or
    // an OCR pass must not manufacture a newer observation.
    private var captureTime: ContinuousClock.Instant?

    public init(
        monitor: Monitor, monitors: [Monitor] = [], focus: Focus, image: CGImage? = nil, sample: Luma? = nil,
        words: [WordBox] = [], mouse: Spot? = nil, taken: Date? = nil, windowBounds: CGRect? = nil
    ) {
        self.taken = taken ?? Date()
        captureTime = taken == nil ? .now : nil
        self.monitor = monitor
        self.monitors = monitors.isEmpty ? [monitor] : monitors
        self.focus = focus
        self.windowBounds = windowBounds
        self.image = image
        self.words = words
        self.mouse = mouse
        self.sample = sample ?? image.flatMap { Luma(image: $0) }
    }

    func capturedAfter(_ old:Snapshot) -> Bool {
        guard taken == old.taken else { return taken > old.taken }
        guard let captureTime, let earlier = old.captureTime else { return false }
        return captureTime > earlier
    }

    /// OCR may finish after the planner. Attach it to the exact same frame
    /// without carrying forward any one-off draft verification.
    func withLabels(_ labels: [WordBox]) -> Snapshot {
        var frame = Snapshot(monitor: monitor, monitors: monitors, focus: focus, image: image, sample: sample,
                             words: labels, mouse: mouse, taken: taken, windowBounds: windowBounds)
        frame.captureTime = captureTime
        frame.otherWindow = otherWindow
        frame.browserTitleID = browserTitleID
        // Labelling the same capture does not change its AX identity.
        // This is not a value check: readback still runs before key-down.
        frame.editorWrite = editorWrite
        return frame
    }

    /// Metadata reads omit the field's selection and rectangle. Compare
    /// stable identifiers and window geometry, never the editor's contents.
    func canKeepCue(from old: Snapshot) -> Bool {
        !focus.secure && !old.focus.secure && !Boundary.restricted(focus.bundle)
            && monitor == old.monitor && monitors == old.monitors && focus.sameWindow(as: old.focus)
            && windowBounds == old.windowBounds && focus.field == old.focus.field
            && focus.textFocus == old.focus.textFocus
    }

    /// Only a measured editor in the same window and on the same page can
    /// establish a recipient independent of pixels elsewhere on the display.
    func sameEditor(as old: Snapshot) -> Bool {
        guard canKeepCue(from: old), focus.textFocus == true,
              let field = focus.field, !field.isEmpty, case .bounds(let frame) = focus.editorArea,
              browserTitleID == old.browserTitleID,
              focus.editorArea == old.focus.editorArea, !frame.isEmpty, monitor.bounds.contains(frame)
        else { return false }
        return true
    }

    /// A first post-write sample can contain a new layout. Match it to
    /// the pre-write frame through the very write that just finished.
    func witnessedWrite(_ version:UUID, since before:Snapshot) -> Bool {
        capturedAfter(before) && monitor == before.monitor && monitors == before.monitors &&
            browserTitleID == before.browserTitleID && confirmsWrite(version,from:before.focus)
    }

    /// Only for readback of a pending Return, never for reusing a pointer
    /// position or typing into an editor after a change of layout.
    func sameWrittenEditor(as old: Snapshot) -> Bool {
        guard let version = editorWrite ?? old.editorWrite else { return sameEditor(as:old) }
        return old.editorWrite == version && browserTitleID == old.browserTitleID &&
            monitor == old.monitor && monitors == old.monitors && confirmsWrite(version,from:old.focus)
    }

    func stableEditor(for action: SailAction, since old: Snapshot) -> Bool {
        guard sameEditor(as: old), case .bounds(let frame) = focus.editorArea else { return false }
        switch action {
        case .text: return true
        case .key(let key) where key.description == "command+a" || key.description == "return":
            // Only disregard motion outside the unchanged editor.
            guard let sample, let prior = old.sample else { return false }
            let origin = monitor.normalized(frame.origin)
            let box = Patch(origin.x, origin.y, frame.width / monitor.bounds.width, frame.height / monitor.bounds.height)
            return sample.difference(from: prior, area: box) == 0
        default: return false
        }
    }

    public func significantlyDiffers(from old: Snapshot) -> Bool {
        if old.monitor != monitor || !focus.sameWindow(as: old.focus) { return true }
        if let a = sample, let b = old.sample { return a.difference(from: b) > 0.0035 }
        return words != old.words
    }
    public func changed(near spot: Spot, from old: Snapshot) -> Bool {
        // Ambiguous comparisons still invalidate a preview. They cannot
        // serve as positive evidence that an input reached its target.
        localChange(near:spot,from:old) ?? true
    }
    func localChange(near spot:Spot, from old:Snapshot, width:Double = 100) -> Bool? {
        guard spot.valid, monitor == old.monitor, monitor.bounds.width > 0, monitor.bounds.height > 0 else { return nil }
        let area = monitor.pointerArea(at:spot,width:width)
        guard area.valid else { return nil }
        if let a = image, let b = old.image {
            guard a.width == b.width, a.height == b.height,
                let ca = a.part(area), let cb = b.part(area),
                let ga = Luma(image: ca, maxSide: 128), let gb = Luma(image: cb, maxSide: 128),
                ga.width == gb.width, ga.height == gb.height
            else { return nil }
            return ga.difference(from: gb, threshold: 26) > 0.014
        }
        if let a = sample, let b = old.sample {
            guard a.width == b.width, a.height == b.height else { return nil }
            return a.difference(from: b, area: area) > 0.02
        }
        return words.filter({ area.contains($0.area.center) }) != old.words.filter({ area.contains($0.area.center) })
    }
}

extension CGImage {
    public func part(_ area: Patch) -> CGImage? {
        guard area.valid else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        return cropping(to: area.rect(in: rect).integral.intersection(rect))
    }
    public func smaller(maxSide: Int) -> CGImage? {
        guard maxSide >= 8, width > 0, height > 0 else { return nil }
        if maxSide >= max(width, height) { return self }
        let raster = PictureRaster(self, limit: maxSide)
        let w = raster.width, h = raster.height
        guard
            let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(self, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
    public func jpeg(maxSide: Int, quality: Double = 0.8) throws -> Data {
        let bytes = NSMutableData()
        guard let source = smaller(maxSide: maxSide),
            let sink = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
        else {
            throw SailError("无法缩放画面。")
        }
        let options = [kCGImageDestinationLossyCompressionQuality: min(1, max(0.25, quality))]
        CGImageDestinationAddImage(sink, source, options as CFDictionary)
        guard CGImageDestinationFinalize(sink) else { throw SailError("画面编码失败。") }
        return bytes as Data
    }
}

/// A small, local-only spatial fingerprint. The same unit is used regardless of the Retina scale.
public struct Luma: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let pixels: [UInt8]
    public init?(width: Int, height: Int, pixels: [UInt8]) {
        guard (1...16384).contains(width), (1...16384).contains(height), pixels.count == width * height else {
            return nil
        }
        self.width = width
        self.height = height
        self.pixels = pixels
    }
    public init?(image: CGImage, maxSide: Int = 448) {
        guard maxSide > 0, maxSide <= 4096 else { return nil }
        let ratio = min(1, Double(maxSide) / Double(max(image.width, image.height)))
        let w = max(1, Int((Double(image.width) * ratio).rounded()))
        let h = max(1, Int((Double(image.height) * ratio).rounded()))
        var values = [UInt8](repeating: 0, count: w * h)
        let painted = values.withUnsafeMutableBytes { storage -> Bool in
            guard
                let ctx = CGContext(
                    data: storage.baseAddress, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard painted else { return nil }
        self.init(width: w, height: h, pixels: values)
    }
    public func difference(from old: Self, area: Patch = .full, threshold: Int = 20) -> Double {
        #if VOX_ENGINE && canImport(VoxCompute)
            if let fraction = acceleratedDifference(from: old, area: area, threshold: threshold) { return fraction }
        #endif
        return baselineDifference(from: old, area: area, threshold: threshold)
    }
    func baselineDifference(from old: Self, area: Patch = .full, threshold: Int = 20) -> Double {
        guard width == old.width && height == old.height && area.valid else { return 1 }
        let r = area.rect(in: CGRect(x: 0, y: 0, width: width, height: height)).integral
        let x0 = max(0, Int(r.minX))
        let x1 = min(width, Int(r.maxX))
        let y0 = max(0, Int(r.minY))
        let y1 = min(height, Int(r.maxY))
        guard x0 < x1, y0 < y1 else { return 1 }
        var changed = 0
        for y in y0..<y1 {
            for i in (y * width + x0)..<(y * width + x1) where abs(Int(pixels[i]) - Int(old.pixels[i])) > threshold {
                changed += 1
            }
        }
        return Double(changed) / Double((x1 - x0) * (y1 - y0))
    }
}

public struct Stillness: Sendable {
    public let minimum: TimeInterval
    public let quiet: TimeInterval
    public let deadline: TimeInterval
    private var lastMotion: TimeInterval?
    public init(minimum: TimeInterval = 0.34, quiet: TimeInterval = 0.15, deadline: TimeInterval = 1.7) {
        self.minimum = minimum
        self.quiet = quiet
        self.deadline = deadline
    }
    func waitMilliseconds(elapsed: TimeInterval, interval: Int) -> Int {
        let due = min(deadline, lastMotion.map { $0 + quiet } ?? minimum)
        let remaining = max(0, due - elapsed)
        let stride = lastMotion == nil ? max(interval, 50) : max(interval, 66)
        return max(5, min(stride, Int((remaining * 1000).rounded(.up))))
    }
    public mutating func ready(after seconds: TimeInterval, moved: Bool) -> Bool {
        if seconds >= deadline { return true }
        if moved { lastMotion = seconds }
        if let lastMotion { return seconds - lastMotion >= quiet }
        return seconds >= minimum
    }
}
