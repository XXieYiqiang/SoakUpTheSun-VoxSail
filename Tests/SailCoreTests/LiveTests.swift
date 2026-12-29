import Foundation
import Testing
@testable import SailCore

/// Synthetic Live transcript and Luna-style decisions. Use virtual delivery times
/// so packet reordering, long pauses and takeover are repeatable offline.
enum LiveFixture {
    // Ten synthetic prompts in one Live 1.2 call with Luna disabled. Mean
    // onset-to-first-text 1829.8 ms, first associated decision 1967.6 ms.
    // Scores below are fixtures, not predictions from the live service.
    static let firstTextMS = 1830
    static let decisionLagMS = 138
    static let tailMS = 1350
    struct Utterance: Sendable {
        let prefix: String
        let ending: String
        let durationMS: Int
        let planning: Bool
        var text: String { prefix + ending }
        init(_ prefix: String, _ ending: String, _ durationMS: Int, planning: Bool = false) {
            self.prefix = prefix
            self.ending = ending
            self.durationMS = durationMS
            self.planning = planning
        }
    }

    static let utterances = [
        Utterance("请帮我打开", "日历", 1560),
        Utterance("请点击", "搜索框", 1584),
        Utterance("请向下", "滚动三行。", 1828),
        Utterance("麻烦你把右边的", "保存按钮圈出来", 3151, planning: true),
        Utterance("请打开", "备忘录,然后新建一条笔记。", 3187),
        Utterance("请切回", "我刚才的第一个任务", 2478, planning: true),
        Utterance("请把这段话", "输入到搜索框里,先别提交", 3792, planning: true),
        Utterance("帮我找到", "最下面一行的详情按钮,把它标出来", 4239, planning: true),
        Utterance("帮我打开", "浏览器搜索明天上海的天气,然后等我操作。", 4865, planning: true),
        Utterance("请打开", "备忘录,不对,改成打开日历,然后标出今天的日期", 5117, planning: true),
    ]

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
    @Test(arguments: ["，", ",", "。", " ", " ，。"])
    func punctuationCanOnlyReuseAnOrdinaryVerdict(_ punctuation: String) throws {
        let start = ContinuousClock.now.advanced(by: .milliseconds(LiveFixture.firstTextMS))
        let tail = start.advanced(by: .milliseconds(90))
        let scored = start.advanced(by: .milliseconds(LiveFixture.decisionLagMS))
        for text in ["请打开日历", "输入今天", "输入「明天」", "Type example"] {
            var session = try LiveFixture.started()
            _ = try session.consume(LiveFixture.input(text, id: "first"), now: start)
            _ = try session.consume(LiveFixture.input(punctuation, id: "end", from: 900, to: 920), now: tail)
            let old = try session.consume(LiveFixture.decision("first"), now: scored)
            if text == "请打开日历" {
                #expect(old == .admit(1, 2, text + punctuation, false))
                #expect(try session.consume(LiveFixture.decision("end"), now: scored) == .none)
            } else {
                #expect(old == .none)
                #expect(session.scoredOpening == nil)
                #expect(session.awaitingVerdict)
            }
        }
    }

    @Test(arguments: ["别动", "不 对", "暂 停", "取消", "停止", "不要执行", "先停一下"])
    func splitInterruptionsRemainEffective(_ interruption: String) {
        let words = "请帮我打开日历，" + interruption
        let split = words.index(before: words.endIndex)
        #expect(ConversationCue.cutsLiveInput(words, since: String(words[..<split])) ||
                ConversationCue.cutsLiveInput(String(words[..<split]), since: "请帮我打开日历，"))
        #expect(!ConversationCue.cutsLiveInput("输入「\(interruption)」", since: "输入「"))
        #expect(!ConversationCue.cutsLiveInput(words + "。", since: words))
    }

    @Test(arguments: LiveFixture.utterances, [1, LiveFixture.decisionLagMS, 322])
    func replayCalibratedUtterance(_ sample: LiveFixture.Utterance, lag: Int) throws {
        var session = try LiveFixture.started()
        let onset = ContinuousClock.now
        let first = onset.advanced(by: .milliseconds(LiveFixture.firstTextMS))
        let last = onset.advanced(by: .milliseconds(sample.durationMS + LiveFixture.tailMS))
        let split = sample.durationMS / 2
        let head = try LiveFixture.input(sample.prefix, id: "head", to: split)
        let tail = try LiveFixture.input(sample.ending, id: "tail", from: split, to: sample.durationMS)
        #expect(try session.consume(head, now: first) == .words(1, sample.prefix))
        let pending = try LiveFixture.decision("head", stage: "unfinished")
        let assessed = try session.consume(pending, now: first.advanced(by: .milliseconds(lag)))
        if case .admit = assessed { Issue.record("未说完的半句不应执行") }
        #expect(try session.consume(tail, now: last) == .words(1, sample.text))
        let decision = try LiveFixture.decision("tail", stage: sample.planning ? "needs_plan" : "ready")
        let verdict = try session.consume(decision, now: last.advanced(by: .milliseconds(lag)))
        #expect(verdict == .admit(1, 2, sample.text, sample.planning))
    }

    @Test func oldVerdictArrivesAfterCorrection() throws {
        var session = try LiveFixture.started()
        let first = ContinuousClock.now.advanced(by: .milliseconds(LiveFixture.firstTextMS))
        let old = "请打开备忘录"
        let revision = "，不对，改成打开日历"
        _ = try session.consume(LiveFixture.input(old, id: "old"), now: first)
        _ = try session.consume(LiveFixture.input(revision, id: "new", from: 900, to: 2200),
                                now: first.advanced(by: .milliseconds(90)))
        let late = first.advanced(by: .milliseconds(LiveFixture.decisionLagMS))
        #expect(try session.consume(LiveFixture.decision("old"), now: late) == .none)
        #expect(session.scoredOpening == nil)
        let latest = try session.consume(LiveFixture.decision("new"), now: late.advanced(by: .milliseconds(90)))
        #expect(latest == .admit(1, 2, old + revision, false))
        #expect(try Commands.parse(old + revision) == [.doAction(.launch("日历"))])
    }

    @Test(arguments: [", no,", " actually,", ", actually,", ", No,", ", Actually,", "，no，", "，actually，",
                      ",no,", "， no，", "， Actually，", ",  no,", ",\tNo,", "，  actually，"])
    func englishCorrectionsSurviveEveryPacketBoundary(_ revision: String) throws {
        let before = "open Safari"
        let withdrawn = before + revision
        let last = revision.last == "，" ? "打开日历" : "open Calendar"
        let words = withdrawn + " " + last
        #expect(ConversationCue.cutsLiveInput(withdrawn, since: before))
        #expect(!ConversationCue.hasReplacement(withdrawn))
        #expect(try Commands.parse(withdrawn) == nil)
        #expect(ConversationCue.hasReplacement(words))
        #expect(try Commands.parse(words) == [.doAction(.launch(last == "打开日历" ? "日历" : "Calendar"))])
        var count = 0
        var partial = before
        for c in words.dropFirst(before.count) {
            let earlier = partial
            partial.append(c)
            if ConversationCue.cutsLiveInput(partial, since: earlier) { count += 1 }
        }
        #expect(count == 1)
        for literal in ["输入「\(words)」", "TyPe \(words)", "点击「\(words)」", "他说\(words)"] {
            #expect(!ConversationCue.cutsLiveInput(literal))
            #expect(!ConversationCue.hasReplacement(literal))
        }
        #expect(!ConversationCue.hasReplacement(withdrawn + " 确认执行"))
    }

    @Test func aCorrectionNeedsANewGoal() throws {
        let withdrawn = "Open Safari, no, "
        for other in ["OK", "Confirm", "Click Confirm", "确认这一步", "Open", "click", "不要执行"] {
            #expect(!ConversationCue.hasReplacement(withdrawn + other))
        }
        for other in ["Open Calendar", "Click Save", "Type Hello", "Press Tab"] {
            #expect(ConversationCue.hasReplacement(withdrawn + other))
            #expect(try Commands.parse(withdrawn + other) == Commands.parse(other))
        }
        for text in ["click No", "open Notion", "type No, actually, press Tab", "click “No, actually, Cancel”"] {
            #expect(!ConversationCue.cutsLiveInput(text))
        }
    }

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
