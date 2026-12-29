import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import SailCore
import ScreenCaptureKit

/// Hardware frames stay within one filter. A blank, suspended, stopped or retired stream
/// discards its last surface immediately, even if a delayed output callback is pending.
final class VideoMailbox: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var dead = false
    private var latest: CVPixelBuffer?
    private var sequence = 0
    private var generation = 0
    private var seenAt = 0.0
    private var capturedAt = 0.0
    private var idle = false
    private var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    func stream(_ stream: SCStream, didStopWithError error: Error) { retire() }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
            let metadata = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]], let value = metadata.first?[.status] as? Int,
            let status = SCFrameStatus(rawValue: value)
        else { return }
        accept(status, buffer: sampleBuffer.imageBuffer, now: ProcessInfo.processInfo.systemUptime)
    }
    func accept(_ status: SCFrameStatus, buffer: CVPixelBuffer?, now: TimeInterval) {
        lock.lock()
        defer {
            let waiting = listeners.values
            lock.unlock()
            // Never queue surfaces or resume readers while holding the lock.
            for listener in waiting { listener.yield(()) }
        }
        guard !dead else { return }
        switch status {
        case .complete, .started:
            guard let buffer else { return }
            latest = buffer
            capturedAt = now
            idle = false
        case .idle:
            guard latest != nil else { return }
            idle = true
        default:
            latest = nil
            generation &+= 1
            idle = false
            if status == .stopped { dead = true }
        }
        seenAt = now
        sequence &+= 1
    }
    func retire() {
        lock.lock()
        dead = true
        latest = nil
        let waiting = listeners.values
        listeners.removeAll()
        lock.unlock()
        for listener in waiting { listener.finish() }
    }
    struct Sample {
        var revision: Int
        fileprivate let generation: Int
        var updated: TimeInterval
        var buffer: CVPixelBuffer
        var idle: Bool
    }
    func sample(after:TimeInterval? = nil) throws -> Sample? {
        lock.lock()
        defer { lock.unlock() }
        guard !dead else { throw SailError("屏幕采集流已结束。") }
        // An idle callback refreshes the clock but not the actual pixels.
        if let after, capturedAt < after { return nil }
        guard let latest else { return nil }
        return Sample(revision: sequence, generation: generation, updated: seenAt, buffer: latest, idle: idle)
    }

    /// A copy can outlive the surface that was current when it began.
    /// Normal frame delivery is fine. A blank, suspension or stop invalidates
    /// the old pixels even if the stream has already resumed.
    func stillValid(_ sample: Sample) -> Bool {
        lock.withLock { !dead && latest != nil && sample.generation == generation }
    }

    /// Wait for a change only when the latest frame is ineligible. Each
    /// reader checks its own speech boundary, verification revision and age.
    @MainActor func waitForSample(after: TimeInterval?, excluding revision: Int?,
                                  maxAge: TimeInterval, until deadline: TimeInterval) async throws -> Sample? {
        func eligible() throws -> Sample? {
            try Task.checkCancellation()
            guard let frame = try sample(after: after), frame.revision != revision,
                  ProcessInfo.processInfo.systemUptime - frame.updated < maxAge else { return nil }
            return frame
        }
        if let ready = try eligible() { return ready }
        guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
        let id = UUID()
        let (changes, listener) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lock.withLock { listeners[id] = listener }
        defer {
            lock.withLock { listeners[id] = nil }
            listener.finish()
        }
        // A frame or retirement may have arrived between the first check and subscription.
        if let ready = try eligible() { return ready }
        let timeout = Task {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
            listener.finish()
        }
        defer { timeout.cancel() }
        for await _ in changes {
            if let ready = try eligible() { return ready }
            if ProcessInfo.processInfo.systemUptime >= deadline { return nil }
        }
        return try eligible()
    }

    /// Copy on request, not on every incoming frame. Never pin ScreenCaptureKit's IOSurface
    /// pool for the lifetime of an OCR operation, a user confirmation or a network call.
    static func copy(_ frame: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA,
            CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        let width = CVPixelBufferGetWidth(frame)
        let height = CVPixelBufferGetHeight(frame)
        let row = CVPixelBufferGetBytesPerRow(frame)
        guard width > 0, height > 0, row >= width * 4, row * height < 120_000_000,
            let address = CVPixelBufferGetBaseAddress(frame),
            let source = CGDataProvider(data: Data(bytes: address, count: row * height) as CFData)
        else { return nil }
        let format = CGBitmapInfo.byteOrder32Little.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: format,
            provider: source, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Only the most recent display geometry and smoothed copy time survive
/// between bursts. Delivery waits (including idle frames) are not copy work.
struct CapturePacing {
    private var display: UInt32?
    private var size = CGSize.zero
    private var copyTime: TimeInterval?

    mutating func rate(display: UInt32, size: CGSize, ceiling: Int, refresh: Int, constrained: Bool) -> Int {
        if self.display != display || self.size != size {
            self.display = display
            self.size = size
            copyTime = nil
        }
        let hz = (5...500).contains(refresh) ? refresh : 60
        let nominal = Double(min(hz, max(5, ceiling)))
        // Start from 1080p at the configured ceiling. Share the increase in
        // pixel traffic between frame size and frequency, then let measured
        // cost take precedence. Reserve at least half a period for the reader.
        let pixels = Double(size.width) * Double(size.height)
        let scale = pixels.isFinite ? sqrt(max(1, pixels / (1920 * 1080))) : 1
        var target = nominal / scale
        if let copyTime { target = min(target, 0.5 / copyTime) }
        if constrained { target = min(target, nominal / 2) }
        // Avoid starving a fresh pre-input check. Use a whole number of
        // display refreshes per sample, without exceeding the requested cap.
        let budget = max(nominal / 2, target.rounded())
        let stride = Int(ceil(Double(hz) / budget))
        return max(5, hz / stride)
    }

    mutating func copied(in seconds: TimeInterval) {
        guard seconds.isFinite, seconds > 0 else { return }
        // Bound a one-off scheduling stall to a single freshness window.
        let sample = min(0.120, seconds)
        let previous = copyTime ?? sample
        copyTime = previous + (sample - previous) * (sample > previous ? 0.5 : 0.25)
    }
}

/// Short-lived, screen-only burst. A click check will never accept an older
/// unconfirmed idle canvas. Slow or missing delivery falls back to one fresh still.
@MainActor final class FramePump {
    private var stream: SCStream?
    private var receiver: VideoMailbox?
    private var source: SCContentFilter?
    private var stop: Task<Void, Never>?
    private var opening: Task<Void, Error>?
    private var token = UUID()
    private var size = CGSize.zero
    private var frequency = 0
    private var requestedFPS = 0
    private var adaptiveDisplay: UInt32?
    private var pacing = CapturePacing()
    private(set) var consecutive = 0
    private(set) var fallback = 0

    func activeBurstRate(for display: UInt32) -> Int? {
        guard stream != nil, adaptiveDisplay == display else { return nil }
        return frequency
    }

    func clear() {
        token = UUID()
        stop?.cancel()
        stop = nil
        receiver?.retire()
        receiver = nil
        source = nil
        let pending = opening
        opening = nil
        if let stream {
            Task {
                _ = try? await pending?.value
                try? await stream.stopCapture()
            }
        }
        stream = nil
    }

    private func open(_ filter: SCContentFilter, config: SCStreamConfiguration, fps: Int, adaptiveDisplay: UInt32?) throws {
        clear()
        let sink = VideoMailbox()
        let ceiling = min(60, max(5, fps))
        let dimensions = CGSize(width: config.width, height: config.height)
        let rate: Int
        if let adaptiveDisplay {
            let screen = NSScreen.screens.first { $0.quartzID == adaptiveDisplay }
            let process = ProcessInfo.processInfo
            let constrained = process.isLowPowerModeEnabled || process.thermalState == .serious ||
                process.thermalState == .critical
            rate = pacing.rate(display: adaptiveDisplay, size: dimensions, ceiling: ceiling,
                               refresh: screen?.maximumFramesPerSecond ?? 60, constrained: constrained)
        } else {
            rate = ceiling
        }
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(rate))
        config.queueDepth = 4
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.capturesAudio = false
        config.showsCursor = false
        let next = SCStream(filter: filter, configuration: config, delegate: sink)
        let queue = DispatchQueue(label: "net.voxsail.frames", qos: .userInitiated)
        try next.addStreamOutput(sink, type: .screen, sampleHandlerQueue: queue)
        size = dimensions
        requestedFPS = fps
        self.adaptiveDisplay = adaptiveDisplay
        frequency = rate
        receiver = sink
        source = filter
        stream = next
        opening = Task { try await next.startCapture() }
    }

    func read(_ filter: SCContentFilter, config: SCStreamConfiguration, fps: Int, verify: Bool,
              after:TimeInterval? = nil, adaptiveDisplay: UInt32? = nil) async throws -> CGImage
    {
        func still() async throws -> CGImage {
            try Task.checkCancellation()
            let current = token
            fallback += 1
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            try Task.checkCancellation()
            guard current == token else { throw CancellationError() }
            return image
        }
        try Task.checkCancellation()
        stop?.cancel()
        do {
            // A changing estimate must never interrupt a pending verification.
            if source !== filter || size != CGSize(width: config.width, height: config.height) ||
                fps != requestedFPS || adaptiveDisplay != self.adaptiveDisplay {
                try open(filter, config: config, fps: fps, adaptiveDisplay: adaptiveDisplay)
            }
        } catch {
            return try await still()
        }
        let ticket = token
        defer {
            if ticket == token {
                stop?.cancel()
                stop = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(780)) } catch { return }
                    guard let self, token == ticket else { return }
                    self.clear()
                }
            }
        }
        do {
            try await opening?.value
            try Task.checkCancellation()
            guard ticket == token, let receiver else { throw CancellationError() }
            opening = nil
            let start = ProcessInfo.processInfo.systemUptime
            let first = try receiver.sample()?.revision
            // An idle notification advances the stream revision but keeps the
            // previous pixel buffer. Verification needs a new capture.
            let capturedSince = verify ? max(start, after ?? start) : after
            let interval = max(0.028, 1.0 / Double(frequency))
            let until = start + (first == nil ? 0.52 : (verify ? interval + 0.016 : 0.008))
            let frame = try await receiver.waitForSample(
                after: capturedSince, excluding: verify ? first : nil,
                maxAge: verify ? 0.120 : 0.45, until: until)
            try Task.checkCancellation()
            guard token == ticket else { throw CancellationError() }
            if let frame {
                let now = ProcessInfo.processInfo.systemUptime
                let copy = await Task.detached(priority: .userInitiated) { VideoMailbox.copy(frame.buffer) }.value
                try Task.checkCancellation()
                guard token == ticket else { throw CancellationError() }
                if let copy, receiver.stillValid(frame) {
                    if adaptiveDisplay != nil {
                        pacing.copied(in: ProcessInfo.processInfo.systemUptime - now)
                    }
                    consecutive += 1
                    return copy
                }
            }
        } catch is CancellationError { throw CancellationError() } catch {
            guard token == ticket else { throw CancellationError() }
            clear()
        }
        return try await still()
    }
}
