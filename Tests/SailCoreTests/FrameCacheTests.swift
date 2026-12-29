import CoreGraphics
import Foundation
import Testing
@testable import MacBridge
import SailCore

@MainActor
struct FrameCacheTests {
    private let focus = Focus(application: "演示", bundle: "demo", process: 42, window: 5, field: "标题")
    private let monitor = Monitor(id: 1, label: "主屏", bounds: CGRect(x: 0, y: 0, width: 800, height: 450))

    private func image(changed: Bool = false) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: 800, height: 450, bitsPerComponent: 8, bytesPerRow: 3_200,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(monitor.bounds)
        if changed {
            context.setFillColor(gray: 0.95, alpha: 1)
            context.fill(CGRect(x: 13, y: 20, width: 1, height: 1))
        }
        return try #require(context.makeImage())
    }

    @Test func identicalPixelsSkipRecognitionButTinyChangesDoNot() async throws {
        let reader = ScreenReader()
        defer { reader.clear() }
        let a = try image()
        let b = try image()
        let changed = try image(changed: true)
        let original = try #require(Luma(image: a))
        let other = try #require(Luma(image: changed))
        #expect(original.difference(from: other) == 0)
        #expect(FrameSignature(a) == FrameSignature(b))
        #expect(FrameSignature(a) != FrameSignature(changed))
        var calls = 0
        func read(_ frame: CGImage) async throws -> [WordBox] {
            try await reader.words(in: frame, monitor: monitor, focus: focus) { _ in
                calls += 1
                return [WordBox("读到\(calls)", .full)]
            }
        }
        let first = try await read(a)
        let second = try await read(b)
        #expect(first == second)
        #expect(calls == 1)
        let third = try await read(changed)
        #expect(first != third)
        #expect(calls == 2)
    }

    @Test func sameImageInAnotherEditorOrDisplayIsReadAgain() async throws {
        let reader = ScreenReader()
        defer { reader.clear() }
        let frame = try image()
        var next = focus
        next.field = "正文"
        var second = monitor
        second.id = 2
        for (i, scene) in [(monitor, focus), (monitor, next), (second, next)].enumerated() {
            let label = "完整结果\(i)"
            let words = try await reader.words(in: frame, monitor: scene.0, focus: scene.1) { _ in
                [WordBox(label, .full)]
            }
            #expect(words.first?.text == label)
        }
        reader.clear()
        let result = try await reader.words(in: frame, monitor: second, focus: next) { _ in [] }
        #expect(result.isEmpty)
    }

    @Test func lateRecognitionCannotRestoreAClearedCache() async throws {
        let reader = ScreenReader()
        defer { reader.clear() }
        let frame = try image()
        await #expect(throws: CancellationError.self) {
            try await reader.words(in: frame, monitor: monitor, focus: focus) { _ in
                reader.clear()
                return [WordBox("已失效", .full)]
            }
        }
        let after = try await reader.words(in: frame, monitor: monitor, focus: focus) { _ in [] }
        #expect(after.isEmpty)
    }
}
