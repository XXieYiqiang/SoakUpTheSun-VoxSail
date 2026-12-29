import CoreVideo
import Foundation
import ScreenCaptureKit
import Testing
@testable import MacBridge
import SailCore

/// Inject synthetic frames. These tests never create an SCStream or read a display.
@MainActor
struct VideoMailboxTests {
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func pixels() throws -> CVPixelBuffer {
        var frame: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 32, 16, kCVPixelFormatType_32BGRA, nil, &frame)
        #expect(status == kCVReturnSuccess)
        return try #require(frame)
    }

    @Test func cachedPixelsAreEligibleOnlyWithinTheirOwnWindow() async throws {
        let box = VideoMailbox()
        let buffer = try pixels()
        let stamp = now
        box.accept(.started, buffer: buffer, now: stamp)
        let frame = try await box.waitForSample(after: stamp, excluding: nil, maxAge: 0.45, until: stamp)
        #expect(frame?.buffer === buffer)
        #expect(VideoMailbox.copy(buffer)?.width == 32)
        let same = try await box.waitForSample(after: stamp, excluding: frame?.revision, maxAge: 0.12, until: stamp)
        #expect(same == nil)
        box.accept(.complete, buffer: buffer, now: stamp - 1)
        let stale = try await box.waitForSample(after: nil, excluding: nil, maxAge: 0.45, until: now)
        #expect(stale == nil)
    }

    @Test func idleAdvancesRevisionWithoutRecapturing() async throws {
        let box = VideoMailbox()
        box.accept(.complete, buffer: try pixels(), now: now - 1)
        let first = try #require(try box.sample())
        let boundary = now
        box.accept(.idle, buffer: nil, now: now)
        let second = try #require(try box.sample())
        #expect(second.revision != first.revision)
        #expect(second.idle)
        #expect(try box.sample(after: boundary) == nil)
        let result = try await box.waitForSample(after: boundary, excluding: first.revision,
                                                 maxAge: 0.12, until: now + 0.008)
        #expect(result == nil)
    }

    @Test func newCaptureWakesAllReadersAndBlankDiscardsIt() async throws {
        let box = VideoMailbox()
        box.accept(.complete, buffer: try pixels(), now: now - 0.1)
        let first = try #require(try box.sample())
        let start = now
        let readers = (0..<12).map { _ in
            Task { @MainActor in
                try await box.waitForSample(after: start, excluding: first.revision,
                                            maxAge: 0.45, until: start + 1)
            }
        }
        try await Task.sleep(for: .milliseconds(2))
        box.accept(.idle, buffer: nil, now: now)
        box.accept(.blank, buffer: nil, now: now)
        box.accept(.idle, buffer: nil, now: now)
        #expect(try box.sample() == nil)
        let new = try pixels()
        box.accept(.complete, buffer: new, now: now)
        for reader in readers {
            let frame = try await reader.value
            #expect(frame?.buffer === new)
        }
        box.accept(.suspended, buffer: nil, now: now)
        #expect(try box.sample() == nil)
    }

    @Test func cancellingOneReaderLeavesTheOtherActive() async throws {
        let box = VideoMailbox()
        let deadline = now + 1
        let waiting = Task { @MainActor in
            try await box.waitForSample(after: nil, excluding: nil, maxAge: 0.45, until: deadline)
        }
        let cancelled = Task { @MainActor in
            try await box.waitForSample(after: nil, excluding: nil, maxAge: 0.45, until: deadline)
        }
        try await Task.sleep(for: .milliseconds(2))
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        box.accept(.complete, buffer: try pixels(), now: now)
        let frame = try await waiting.value
        #expect(frame != nil)
    }

    @Test(arguments: [SCFrameStatus.blank, .suspended])
    func copyMustNotOutliveAnInterruption(_ status: SCFrameStatus) throws {
        let box = VideoMailbox()
        let reused = try pixels()
        box.accept(.started, buffer: reused, now: now)
        let copying = try #require(try box.sample())
        box.accept(.idle, buffer: nil, now: now)
        box.accept(.complete, buffer: try pixels(), now: now)
        #expect(box.stillValid(copying))
        box.accept(status, buffer: nil, now: now)
        #expect(!box.stillValid(copying))
        box.accept(.complete, buffer: reused, now: now)
        #expect(!box.stillValid(copying))
        let resumed = try #require(try box.sample())
        #expect(box.stillValid(resumed))
        box.retire()
        #expect(!box.stillValid(resumed))
    }

    @Test(arguments: [true, false])
    func endedStreamsRejectLateFrames(_ explicit: Bool) async throws {
        let box = VideoMailbox()
        let waiting = Task { @MainActor in
            try await box.waitForSample(after: nil, excluding: nil, maxAge: 0.45, until: now + 1)
        }
        try await Task.sleep(for: .milliseconds(2))
        if explicit { box.retire() }
        else { box.accept(.stopped, buffer: nil, now: now) }
        box.accept(.complete, buffer: try pixels(), now: now)
        await #expect(throws: SailError.self) { try await waiting.value }
        #expect(throws: SailError.self) { try box.sample() }
    }
}
