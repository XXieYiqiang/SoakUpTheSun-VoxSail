import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import MacBridge
import SailCore

struct VisionTests {
    private let labels = ["保存", "取消", "新建", "搜索", "允许", "不允许"]

    private func card(outlines: Bool) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: 1_000, height: 640, bitsPerComponent: 8, bytesPerRow: 4_000,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1_000, height: 640))
        let font = CTFontCreateWithName("PingFangSC-Medium" as CFString, 36, nil)
        for (i, title) in labels.enumerated() {
            let box = CGRect(x: 50 + i % 3 * 330, y: 360 - i / 3 * 160, width: 240, height: 72)
            if outlines {
                context.setStrokeColor(gray: 0.4, alpha: 1)
                context.stroke(box, width: 2)
            }
            let text = NSAttributedString(string: title, attributes: [
                .init(kCTFontAttributeName as String): font,
                .init(kCTForegroundColorAttributeName as String): CGColor(gray: 0.08, alpha: 1),
            ])
            context.textPosition = CGPoint(x: box.midX - CGFloat(title.count * 18), y: box.minY + 22)
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
        }
        return try #require(context.makeImage())
    }

    @Test func layoutOnlyUsesDetectedControls() throws {
        let plain = try card(outlines: false)
        #expect(try TextVision.rowLayout(plain) == nil)
        let framed = try card(outlines: true)
        let layout = try #require(try TextVision.rowLayout(framed))
        #expect(layout.peers.count == labels.count)
        #expect(layout.columns == 1)
    }

    @Test func cancelledReadNeverSuppliesLabels() async throws {
        let frame = try card(outlines: false)
        let request = Task {
            try await TextVision.readFrame(frame) {
                try await Task.sleep(for: .seconds(5))
                return [WordBox("迟到", .full)]
            }
        }
        try await Task.sleep(for: .milliseconds(5))
        request.cancel()
        await #expect(throws: CancellationError.self) { try await request.value }
    }

    @Test func standbyResultDoesNotMergeWithPrimary() async throws {
        let rows = try await FrameRead.run(
            after: 1, limit: 1_000,
            primary: {
                try await Task.sleep(for: .seconds(5))
                return [WordBox("旧结果", .full)]
            }, standby: { [WordBox("完整结果", .full)] })
        #expect(rows == [WordBox("完整结果", .full)])
    }

    @Test func deadlineStillStopsAnAsyncRead() async {
        await #expect(throws: SailError.self) {
            try await FrameRead.run(limit: 8, primary: {
                try await Task.sleep(for: .seconds(5))
                return [WordBox("迟到", .full)]
            }, standby: nil)
        }
    }

    // Opt in on a Mac with the Vision language models. Neither route reads a screen.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXSAIL_TEST_VISION"] == "1"))
    func systemVisionMatchesSerialRead() async throws {
        for outlines in [false, true] {
            let image = try card(outlines: outlines)
            let serial = try TextVision.read(image)
            let overlapped = try await TextVision.readFrame(image)
            #expect(serial == overlapped)
            for name in labels {
                #expect(try WordLocator.locate(name, in: overlapped, partial: false).text == name)
            }
        }
    }
}
