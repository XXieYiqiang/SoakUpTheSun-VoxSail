import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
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
    private var seenAt = 0.0
    private var capturedAt = 0.0
    private var idle = false
    func stream(_ stream: SCStream, didStopWithError error: Error) { retire() }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
            let metadata = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]], let value = metadata.first?[.status] as? Int,
            let status = SCFrameStatus(rawValue: value)
        else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let captured = Self.presented((metadata.first?[.displayTime] as? NSNumber)?.uint64Value,
                                      received:mach_absolute_time(), uptime:now)
        accept(status,buffer:sampleBuffer.imageBuffer,now:now,displayed:captured)
    }
    // The sample can sit in the callback queue across a click or a change
    // of page. Convert elapsed host ticks, never compare raw ticks to seconds.
    // Unknown timestamps cannot prove that pixels postdate an input event.
    static func presented(_ tick:UInt64?, received:UInt64, uptime:TimeInterval) -> TimeInterval {
        guard let tick, tick > 0, tick <= received, uptime.isFinite else { return 0 }
        let lag = CMClockMakeHostTimeFromSystemUnits(received-tick).seconds
        return lag.isFinite && lag >= 0 && lag < uptime ? uptime-lag : 0
    }
    func accept(_ status: SCFrameStatus, buffer: CVPixelBuffer?, now: TimeInterval, displayed:TimeInterval? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !dead else { return }
        switch status {
        case .complete, .started:
            guard let buffer else { return }
            latest = buffer
            capturedAt = displayed ?? now
            idle = false
        case .idle:
            guard latest != nil else { return }
            idle = true
        default:
            latest = nil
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
        lock.unlock()
    }
    struct Sample {
        var revision: Int
        var updated: TimeInterval
        let captured: TimeInterval
        var buffer: CVPixelBuffer
        var idle: Bool

        // A transport tick can be fresh while its pixels are old. Compare
        // display time only, including after a tab change or input event.
        func representsNewPixels(after boundary:TimeInterval, now:TimeInterval) -> Bool {
            captured > 0 && captured > boundary && captured <= now && now - captured <= 0.125
        }
    }
    func sample(after:TimeInterval? = nil) throws -> Sample? {
        lock.lock()
        defer { lock.unlock() }
        guard !dead else { throw SailError("屏幕采集流已结束。") }
        // An idle callback refreshes the clock but not the actual pixels.
        if let after, capturedAt < after { return nil }
        guard let latest else { return nil }
        return Sample(revision: sequence, updated: seenAt, captured: capturedAt, buffer: latest, idle: idle)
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
    // Identify the actual backing frame, not the time at which a slow
    // encoder returned it. A screenshot fallback has no stream witness.
    private weak var copiedImage:CGImage?
    private var copiedAt:TimeInterval?

    func currentCapture(of image:CGImage) -> TimeInterval? {
        guard copiedImage === image, let copiedAt, copiedAt > 0, let receiver,
              let current = try? receiver.sample(), current.captured == copiedAt else { return nil }
        return copiedAt
    }

    // Read from the running video feed without changing its cadence,
    // last-sent witness, expiry or encoder queue. Never wait for a frame.
    func borrow(after boundary:TimeInterval, width:Int, height:Int) async -> CGImage? {
        guard let receiver, let sample = try? receiver.sample(),
              sample.representsNewPixels(after:boundary,now:ProcessInfo.processInfo.systemUptime),
              CVPixelBufferGetWidth(sample.buffer) == width, CVPixelBufferGetHeight(sample.buffer) == height
        else { return nil }
        let ticket = token
        let copy = await Task.detached(priority:.userInitiated) { VideoMailbox.copy(sample.buffer) }.value
        guard !Task.isCancelled, token == ticket, self.receiver === receiver,
              let current = try? receiver.sample(), current.captured == sample.captured,
              current.representsNewPixels(after:boundary,now:ProcessInfo.processInfo.systemUptime)
        else { return nil }
        return copy
    }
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
        copiedImage = nil
        copiedAt = nil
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
              after:TimeInterval? = nil, adaptiveDisplay: UInt32? = nil,
              keepWarm:Bool = false) async throws -> CGImage
    {
        let requested = ProcessInfo.processInfo.systemUptime
        stop?.cancel()
        do {
            // A changing estimate must never interrupt a pending verification.
            if source !== filter || size != CGSize(width: config.width, height: config.height) ||
                fps != requestedFPS || adaptiveDisplay != self.adaptiveDisplay {
                try open(filter, config: config, fps: fps, adaptiveDisplay: adaptiveDisplay)
            }
        } catch {
            try Task.checkCancellation()
            fallback += 1
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        }
        let ticket = token
        defer {
            if ticket == token {
                stop?.cancel()
                stop = Task { [weak self] in
                    // Keep the stream, never a pre-input verification frame,
                    // across a model round trip on a live shared display.
                    let idle:Duration = keepWarm ? .seconds(ScreenScope.maximumAge) : .milliseconds(780)
                    do { try await Task.sleep(for: idle) } catch { return }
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
            let first = try receiver.sample()
            // An idle notification advances the stream revision but keeps the
            // previous pixel buffer. Verification needs a new capture.
            // Opening the stream can itself deliver the requested frame.
            // Use display time, not the end of startCapture(), as the fence.
            let capturedSince = verify ? max(requested, after ?? requested) : after
            let interval = max(0.028, 1.0 / Double(frequency))
            let until = start + Self.waitLimit(interval:interval,cold:first == nil,verify:verify)
            while true {
                try Task.checkCancellation()
                guard token == ticket else { throw CancellationError() }
                let now = ProcessInfo.processInfo.systemUptime
                if let frame = try receiver.sample() {
                    let fresh = frame.revision != first?.revision
                    let eligible = capturedSince.map { frame.captured >= $0 } ?? true
                    // The next callback confirmed idle pixels older than
                    // this input. Ask for a fresh still immediately.
                    if !eligible && fresh && frame.idle { break }
                    let acceptable = eligible && (verify
                        ? frame.captured > requested && frame.captured <= now && now - frame.captured < 0.120
                        : now - frame.updated < 0.45)
                    if acceptable {
                        let copy = await Task.detached(priority: .userInitiated) { VideoMailbox.copy(frame.buffer) }
                            .value
                        try Task.checkCancellation()
                        guard token == ticket else { throw CancellationError() }
                        if let copy {
                            if adaptiveDisplay != nil {
                                pacing.copied(in: ProcessInfo.processInfo.systemUptime - now)
                            }
                            consecutive += 1
                            copiedAt = frame.captured
                            copiedImage = copy
                            return copy
                        }
                        break
                    }
                }
                if now >= until { break }
                try await Task.sleep(for: .milliseconds(5))
            }
        } catch is CancellationError { throw CancellationError() } catch {
            guard token == ticket else { throw CancellationError() }
            clear()
        }
        try Task.checkCancellation()
        fallback += 1
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    static func waitLimit(interval:TimeInterval,cold:Bool,verify:Bool) -> TimeInterval {
        if cold {
            // Bound cold start by capture cadence. A missing frame still
            // falls back to a full-resolution shot with the same filter.
            return min(0.45,max(0.115,interval*2.25))
        }
        return verify ? interval + 0.016 : 0.008
    }
}
