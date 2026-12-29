#if DEBUG
import Foundation
import Testing
@testable import MacBridge
@testable import SailCore

/// ScreenCall's debug ingress uses the real transcript, decision, and
/// conversation handlers without a connection, microphone or screen capture.
@MainActor
enum CallFixture {
    private struct Offline: PrivateSessionTransport {
        @MainActor func cancelPending() {}
        func fetch(_ request: URLRequest, api: ModelAPI,
                   update: @escaping @MainActor @Sendable (PlanProgress) -> Void) async throws -> ModelReply {
            Issue.record("离线通话回放不应请求模型")
            throw CancellationError()
        }
    }

    static func started() throws -> ScreenCall {
        let display = Monitor(id: 88, label: "模拟", bounds: CGRect(x: 0, y: 0, width: 1280, height: 800))
        let call = ScreenCall()
        try call.replaySession(on: display, planner: ModelPlanner(session: Offline()), policy: ListeningPolicy())
        return call
    }
}

@MainActor
struct CallReplayTests {
    @Test(arguments: LiveFixture.utterances)
    func onlyTheCompletedRequestReachesTheRouter(_ sample: LiveFixture.Utterance) throws {
        let call = try CallFixture.started()
        defer { call.stop() }
        var requests = [String]()
        call.localEffect = {
            if case .reconsider(let text, _) = $0 { requests.append(text) }
        }
        let split = sample.durationMS / 2
        try call.replayPacket(LiveFixture.input(sample.prefix, id: "a", to: split))
        try call.replayPacket(LiveFixture.decision("a", stage: "unfinished"))
        try call.replayPacket(LiveFixture.input(sample.ending, id: "b", from: split, to: sample.durationMS))
        #expect(requests.isEmpty)
        let last = try LiveFixture.decision("b", stage: sample.planning ? "needs_plan" : "ready")
        try call.replayPacket(last)
        try call.replayPacket(last)
        #expect(requests == [sample.text])
        #expect(call.needsPlanning == sample.planning)
    }

    @Test(arguments: [", no,", " actually,", ", actually,", "，不对，"])
    func retractBeforeTheNewVerdict(_ change: String) throws {
        let call = try CallFixture.started()
        defer { call.stop() }
        var effects = [DuplexConversation.Effect]()
        call.localEffect = { effects.append($0) }
        let first = "open Safari"
        let tail = " open Calendar"
        try call.replayPacket(LiveFixture.input(first, id: "a"))
        try call.replayPacket(LiveFixture.decision("a"))
        #expect(effects.last == .reconsider(first))
        effects.removeAll()
        try call.replayPacket(LiveFixture.input(change, id: "b", from: 900, to: 1250))
        #expect(effects == [.hold])
        try call.replayPacket(LiveFixture.decision("a"))
        try call.replayPacket(LiveFixture.input(tail, id: "c", from: 1250, to: 2050))
        try call.replayPacket(LiveFixture.decision("b"))
        #expect(effects == [.hold])
        #expect(call.awaitingDecision)
        try call.replayPacket(LiveFixture.decision("c"))
        try call.replayPacket(LiveFixture.decision("c"))
        #expect(effects == [.hold, .reconsider(first + change + tail, correcting: true)])
        #expect(!call.awaitingDecision)
    }

    @Test func afterReconnectionOnlyFreshUserSpeechCanStartWork() throws {
        let call = try CallFixture.started()
        defer { call.stop() }
        var requests = [String]()
        call.localEffect = {
            if case .reconsider(let text, _) = $0 { requests.append(text) }
        }
        try call.replayPacket(LiveFixture.input("请帮我打开日历", id: "old"))
        let turn = call.speechTurn
        try call.replayInterruption()
        try call.replayPacket(LiveFixture.decision("old"))
        try call.replayPacket(Data(#"{"type":"session.output_transcript.delta","delta":"点击删除","event_id":"out"}"#.utf8))
        try call.replayPacket(LiveFixture.decision("out"))
        #expect(requests.isEmpty)
        try call.replayPacket(LiveFixture.input("打开备忘录", id: "new"))
        #expect(call.speechTurn > turn)
        try call.replayPacket(LiveFixture.decision("new"))
        #expect(requests == ["打开备忘录"])
    }
}
#endif
