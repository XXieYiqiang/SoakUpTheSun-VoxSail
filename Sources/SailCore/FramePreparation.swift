import CoreGraphics
import Foundation

/// A short-lived derivative of a frame the current session has already
/// received. It cannot act as a capture or as evidence of a UI change.
struct PreparedPicture: Sendable {
    let id: UUID
    let frame: Snapshot
    let encoding: PictureSampling.Encoding
    let jpeg: Data

    static func permitted(_ frame:Snapshot) -> Bool {
        frame.image != nil && frame.windowBounds?.isEmpty == false &&
        !frame.focus.secure && !frame.focus.isDesktop && frame.focus.process > 0 &&
        frame.focus.window != 0 && !Boundary.restricted(frame.focus.bundle)
    }

    static func sameScope(_ a:Snapshot,_ b:Snapshot) -> Bool {
        a.monitor == b.monitor && a.monitors == b.monitors && a.focus == b.focus &&
        a.browserTitleID == b.browserTitleID && a.windowBounds == b.windowBounds &&
        a.otherWindow == b.otherWindow && a.mouse == b.mouse
    }

    func compatible(_ other: Snapshot) -> Bool {
        other.taken >= frame.taken && Self.permitted(other) && Self.sameScope(frame,other)
    }

    /// Called only on the encoder lane. Stable desktops may arrive as
    /// distinct immutable buffers. Never use the motion grid or OCR as a
    /// substitute for equality of the pixels, format and color profile.
    func matches(_ other: Snapshot, encoding expected:PictureSampling.Encoding) -> Bool {
        guard encoding == expected, compatible(other), let a = frame.image, let b = other.image else { return false }
        if a === b { return true }
        guard a.width == b.width, a.height == b.height, a.bytesPerRow == b.bytesPerRow,
              a.bitsPerPixel == b.bitsPerPixel, a.bitsPerComponent == b.bitsPerComponent,
              !a.isMask, !b.isMask, a.bitmapInfo == b.bitmapInfo, a.colorSpace == b.colorSpace,
              a.renderingIntent == b.renderingIntent, a.shouldInterpolate == b.shouldInterpolate,
              a.decode == nil, b.decode == nil, a.height > 0, a.bytesPerRow > 0,
              a.bytesPerRow <= 48 * 1024 * 1024 / a.height,
              let lhs = a.dataProvider?.data, CFDataGetLength(lhs) == a.bytesPerRow * a.height,
              let rhs = b.dataProvider?.data, CFDataGetLength(rhs) == CFDataGetLength(lhs)
        else { return false }
        return CFEqual(lhs,rhs)
    }
}

@MainActor final class FramePreparation {
    typealias Encode = @Sendable (Snapshot,PictureSampling.Encoding) async throws -> Data
    private struct Job {
        let id = UUID()
        let frame: Snapshot
        let profile: PictureSampling.Profile
        let stamp: ContinuousClock.Instant
    }
    private let encode: Encode
    private var worker: Task<Void,Never>?
    private var expiry: Task<Void,Never>?
    private var window: (until:ContinuousClock.Instant, profile:PictureSampling.Profile)?
    private var running: Job?
    private var pending: Job?
    private var cached: PreparedPicture?
    private var cachedProfile: PictureSampling.Profile?
    private var boundary = Date.distantPast
    private var unused = 0
    private var used: UUID?
    private var accepting = false
    private(set) var launched = 0
    var depth: Int { (running == nil ? 0 : 1) + (pending == nil ? 0 : 1) }

    init(encode: @escaping Encode = { frame, format in
        try Task.checkCancellation()
        guard let image = frame.image else { throw CancellationError() }
        return try image.jpeg(maxSide:max(8,format.raster.longSide),quality:format.quality)
    }) { self.encode = encode }

    /// A hint carries no text, goal, credentials or new permissions. A late
    /// frame can satisfy one pending hint, never create an ongoing subscription.
    func hint(_ frame:Snapshot?, profile:PictureSampling.Profile) {
        guard unused < 8 else { return }
        window = (.now + .milliseconds(600),profile)
        if let frame { offer(frame) }
    }

    func offer(_ frame: Snapshot) {
        if !PreparedPicture.permitted(frame) {
            invalidate()
            return
        }
        if let existing = pending?.frame ?? running?.frame ?? cached?.frame,
           !PreparedPicture.sameScope(existing,frame) {
            invalidate()
            return
        }
        guard let hint = window, .now < hint.until, frame.taken > boundary,
              (-0.6...0).contains(frame.taken.timeIntervalSinceNow),
              let image = frame.image else { return }
        window = nil
        if cached?.frame.image === image, cachedProfile == hint.profile { return }
        let job = Job(frame:frame,profile:hint.profile,stamp:.now)
        if let active = running {
            guard active.frame.image !== image || active.profile != hint.profile || !accepting else { return }
            guard frame.taken >= (pending?.frame.taken ?? active.frame.taken) else { return }
            pending = job
        } else {
            start(job)
        }
    }

    private func start(_ job:Job) {
        launched += 1
        running = job
        accepting = true
        let work = encode
        let id = job.id
        LatencyTrace.record(.framePreparation,outcome:.started,request:id,count:depth)
        worker = Task.detached(priority:.utility) { [weak self] in
            guard let image = job.frame.image else { return }
            let encoding = job.profile.opening(job.frame,image:image)
            let bytes = try? await work(job.frame,encoding)
            await self?.finish(id,encoding:encoding,bytes:bytes)
        }
    }

    private func finish(_ id:UUID, encoding:PictureSampling.Encoding, bytes:Data?) {
        guard let job = running, job.id == id else { return }
        let accepted = accepting && pending == nil && job.frame.taken > boundary &&
            job.frame.taken.timeIntervalSinceNow >= -1.1 && bytes?.isEmpty == false
        running = nil
        worker = nil
        LatencyTrace.record(.framePreparation,LatencyTrace.ms(since:job.stamp),
                            outcome:accepted ? .ok : .superseded,request:id,count:depth)
        if accepted, let bytes {
            expiry?.cancel()
            cached = PreparedPicture(id:id,frame:job.frame,encoding:encoding,jpeg:bytes)
            cachedProfile = job.profile
            unused += 1
            expiry = Task { [weak self] in
                do { try await Task.sleep(for:.milliseconds(1100)) } catch { return }
                guard self?.cached?.id == id else { return }
                self?.cached = nil
                self?.cachedProfile = nil
            }
        }
        if let next = pending {
            pending = nil
            if next.frame.taken > boundary, next.frame.taken.timeIntervalSinceNow >= -0.6 { start(next) }
        }
    }

    /// Non-blocking lookup. Never await speculative work from the critical path.
    func lookup(_ frame: Snapshot) -> PreparedPicture? {
        guard let cached, frame.taken > boundary, cached.frame.taken.timeIntervalSinceNow >= -1.1,
              cached.compatible(frame) else { return nil }
        return cached
    }
    func consumed(_ id: UUID) {
        guard used != id else { return }
        used = id
        unused = 0
        LatencyTrace.record(.framePreparedHit,0,request:id)
    }

    func invalidate(at date:Date = Date()) {
        boundary = max(date,boundary)
        window = nil
        cached = nil
        cachedProfile = nil
        pending = nil
        accepting = false
        expiry?.cancel()
        expiry = nil
        worker?.cancel()
        // Let CPU-bound encoding drain before launching a replacement.
    }
}
