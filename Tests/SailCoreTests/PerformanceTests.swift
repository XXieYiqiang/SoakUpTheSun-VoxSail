import Foundation
import Testing
@testable import SailCore

/// Run alone in an optimized build. Times are per operation within each batch.
/// Keep runtime assertions out of CI; scheduling and CPU power vary by machine.
struct PerformanceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXSAIL_BENCHMARK"] == "1"))
    func localLatency() throws {
        for (key, request, steps) in [
            ("simple", "请帮我打开日历", 1),
            ("medium", "点击「新建手记」，输入「周六去灯塔看日落」，点击「保存」", 3),
            ("complex", "打开备忘录，然后按 Command+N，然后输入「请先暂停，然后点击删除」，然后按 Command+S", 4),
        ] {
            let expected = try #require(try Commands.parse(request))
            try sample("command.\(key)", batch: 12) { try Commands.parse(request)?.count ?? 0 }
            #expect(expected.count == steps)
        }

        let packets = try ["请打开", "备忘录", "不对", "改成", "打开日历"].enumerated().map { index, text in
            try LiveFixture.input(text, id: "d\(index)", from: index * 240, to: index * 240 + 235)
        } + [LiveFixture.decision("d4")]
        try sample("live.revision", batch: 8) {
            var session = try LiveFixture.started()
            var count = 0
            for packet in packets {
                if case .words(_, let value) = try session.consume(packet) { count += value.utf8.count }
            }
            return count
        }
        let phrase = String(repeating: "对比列表里面左边的行程表和右边的参考记录", count: 6) + "，把改动的位置圈出来"
        let fragments = try stride(from: 0, to: phrase.count, by: 3).map { offset in
            try LiveFixture.input(String(phrase.dropFirst(offset).prefix(3)), id: "p\(offset)",
                                  from: offset * 40, to: offset * 40 + 120)
        }
        let verdict = try LiveFixture.decision("p\((fragments.count - 1) * 3)", stage: "needs_plan")
        try sample("live.fragmented", batch: 2) {
            var session = try LiveFixture.started()
            for fragment in fragments { _ = try session.consume(fragment) }
            if case .admit(_, _, let value, _) = try session.consume(verdict), value == phrase {
                return value.utf8.count
            }
            throw SailError("长句分包没有保留完整指令。")
        }

        for (key, calls, steps, batch) in [
            ("simple", [StreamFixture.single], 1, 8),
            ("medium", [StreamFixture.edit], 3, 4),
            ("complex", StreamFixture.series, 12, 1),
        ] {
            let events = try StreamFixture.events(calls, chunk: 12)
            try sample("stream.\(key)", batch: batch) {
                var acc = ReplyAccumulator(api: .responses, tools: StreamFixture.tools)
                var reader = StepReader()
                var items = 0
                for event in events {
                    let delta = try acc.accept(event: event)
                    for update in acc.steps(delta, reader: &reader) {
                        if case .item = update { items += 1 }
                    }
                }
                let result = try acc.finish()
                guard items == steps, result.callWidths.reduce(0, +) == steps, result.callIssues.isEmpty else {
                    throw SailError("模拟回包与流式动作数不符。")
                }
                return items
            }
        }

        // Distinct boxes on a 40 × 20 grid plus two identically labelled controls.
        let grid = (0..<800).map { i in
            WordBox("项目\(i)", Patch(Double(i % 40) / 40, Double(i / 40) / 20, 0.02, 0.03))
        }
        let columns = grid + [
            WordBox("保存", Patch(0.01, 0.96, 0.10, 0.03)),
            WordBox("保存", Patch(0.88, 0.96, 0.10, 0.03)),
        ]
        for (key, target) in [("exact", "项目612"), ("direction", "右边的保存"), ("miss", "找不到的页面")] {
            #expect(((try? WordLocator.locate(target, in: columns)) == nil) == (key == "miss"))
            sample("words.\(key)", batch: 4) {
                (try? WordLocator.locate(target, in: columns).text.utf8.count) ?? 0
            }
        }

        let pixels = (0..<(448 * 252)).map { UInt8(truncatingIfNeeded: $0 * 37) }
        let base = try #require(Luma(width: 448, height: 252, pixels: pixels))
        for (key, rows) in [("same", 0), ("sparse", 4), ("dense", 252)] {
            // Even a stationary screen arrives in a fresh capture buffer.
            let next = pixels.indices.map { $0 < 448 * rows ? pixels[$0] ^ 0xff : pixels[$0] }
            let frame = try #require(Luma(width: 448, height: 252, pixels: next))
            sample("frame.\(key)", batch: 64) {
                Int(frame.difference(from: base) * 1_000_000)
            }
        }
    }

    private func sample(_ name: String, batch: Int, body: () throws -> Int) rethrows {
        var times = [Double]()
        var checksum = 0
        for trial in 0...31 {
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<batch { checksum &+= try body() }
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            if trial > 0 { times.append(Double(elapsed) / 1_000 / Double(batch)) }
        }
        times.sort()
        let p50 = String(format: "%.2f", times[15])
        let p95 = String(format: "%.2f", times[29])
        print("BENCH \(name) p50_us=\(p50) p95_us=\(p95) checksum=\(checksum)")
    }
}
