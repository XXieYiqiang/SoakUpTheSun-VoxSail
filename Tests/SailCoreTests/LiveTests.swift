import Foundation
import Testing
@testable import SailCore

/// Synthetic Live transcript and Luna-style decisions. Use virtual delivery times
/// so packet reordering, long pauses and takeover are repeatable offline.
enum LiveFixture {
    static let start = Data(#"{"type":"session.started","session":{"id":"demo","store":false}}"#.utf8)
    static func input(_ text: String, id: String, from: Int = 0, to: Int = 900) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "type": "session.input_transcript.delta", "start_ms": from, "end_ms": to, "event_id": id, "delta": text,
        ])
    }

    static func decision(_ id: String, stage: String = "ready", score: Double = 0.99) throws -> Data {
        let rows: [[String: Any]] = [
            ["name": "user_request", "probability": score],
            ["name": "first_step", "probability": score],
            ["name": "speech_stage", "choice": stage],
        ]
        return try JSONSerialization.data(withJSONObject: [
            "type": "decision.event", "source_event_id": id, "source_event_type": "session.input_transcript.delta",
            "event": ["type": "decision.completed", "decision": ["answers": rows]] as [String: Any],
        ])
    }

    static func started() throws -> LiveOperator {
        var session = LiveOperator(id: "demo", decisions: true, currentProtocol: true)
        guard try session.consume(start) == .ready else { throw SailError("模拟会话未就绪") }
        return session
    }
}

struct LiveTests {
    @Test func eachVerdictBelongsToOneSpelling() throws {
        var session = try LiveFixture.started()
        let speech = try LiveFixture.input("打开日历", id: "one")
        let result = try LiveFixture.decision("one")
        #expect(try session.consume(speech) == .words(1, "打开日历"))
        #expect(try session.consume(speech) == .none)
        #expect(try session.consume(LiveFixture.decision("unknown")) == .none)
        #expect(try session.consume(result) == .admit(1, 1, "打开日历", false))
        #expect(try session.consume(result) == .none)
    }

    @Test func captionAndRefusalNeverAct() throws {
        var session = try LiveFixture.started()
        let caption = Data(#"{"type":"session.output_transcript.delta","delta":"点击发送","event_id":"out"}"#.utf8)
        #expect(try session.consume(caption) == .caption("点击发送"))
        #expect(try session.consume(LiveFixture.decision("out")) == .none)
        _ = try session.consume(LiveFixture.input("他让我点击发送", id: "aside"))
        #expect(try session.consume(LiveFixture.decision("aside", stage: "background", score: 0.01)) == .declined(1))
        #expect(try session.consume(LiveFixture.decision("aside")) == .none)
    }

    @Test func earlierPacketsCannotOvertakeTheLatestRecording() throws {
        var session = try LiveFixture.started()
        _ = try session.consume(LiveFixture.input("打开", id: "first", to: 500))
        _ = try session.consume(LiveFixture.input("日历", id: "last", from: 500, to: 950))
        let late = try LiveFixture.input("备忘录", id: "stale", from: 100, to: 480)
        #expect(try session.consume(late) == .none)
        #expect(try session.consume(LiveFixture.decision("stale")) == .none)
        #expect(try session.consume(LiveFixture.decision("last")) == .admit(1, 2, "打开日历", false))
        #expect(try session.consume(LiveFixture.decision("first")) == .none)
    }

    @Test(arguments: [20, 250, 1_500, 8_000])
    func handBackInvalidatesLateDecision(delayMS: Int) throws {
        var session = try LiveFixture.started()
        let now = ContinuousClock.now
        _ = try session.consume(LiveFixture.input("打开日历", id: "one"), now: now)
        session.handBack(now: now.advanced(by: .milliseconds(10)))
        let result = try LiveFixture.decision("one")
        #expect(try session.consume(result, now: now.advanced(by: .milliseconds(delayMS))) == .none)
    }
}
