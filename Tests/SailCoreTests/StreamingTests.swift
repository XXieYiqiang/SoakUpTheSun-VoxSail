import Foundation
import Testing
@testable import SailCore

@MainActor
struct StreamingTests {
    @Test(arguments: [1, 3, 7, 32, 512])
    func orderedActionsExactlyOnce(_ chunk: Int) throws {
        for calls in [[StreamFixture.single], [StreamFixture.edit], StreamFixture.series] {
            let events = try StreamFixture.events(calls, chunk: chunk)
            let lane = StepStream(boundary: Boundary(), remaining: 12, isPrivate: false)
            defer { lane.cancel() }
            let attempt = UUID()
            var accumulator = ReplyAccumulator(api: .responses, tools: StreamFixture.tools)
            var reader = StepReader()
            var issued = [Instruction]()
            for event in events.dropLast() {
                for _ in 0..<2 {
                    let delta = try accumulator.accept(event: event)
                    for update in accumulator.steps(delta, reader: &reader) {
                        lane.receive(update, from: attempt)
                    }
                    issued += lane.drain()
                }
            }
            #expect(!issued.isEmpty)
            #expect(!accumulator.complete)
            #expect(lane.owns(attempt))
            #expect(!lane.hasIssue)
            let final = try #require(events.last)
            try accumulator.accept(event: final)
            try accumulator.accept(event: final)
            let reply = try accumulator.finish()
            let result = try PlanDecoder.decode(reply.content)
            try lane.validate(result)
            #expect(issued == result.instructions)
            #expect(reply.callWidths.reduce(0, +) == issued.count)
            #expect(reply.callIssues.isEmpty)
            #expect(issued.count == (calls.first == StreamFixture.edit ? 3 : calls.count))
            #expect(lane.drain().isEmpty)
        }
    }

    @Test func laterCallCannotOvertakeMissingFirstCall() throws {
        let events = try StreamFixture.events(Array(StreamFixture.series.prefix(2)), chunk: 512, order: [1, 0])
        var acc = ReplyAccumulator(api: .responses, tools: StreamFixture.tools)
        var reader = StepReader()
        var issued = [Instruction]()
        for (index, event) in events.enumerated() {
            let delta = try acc.accept(event: event)
            for update in acc.steps(delta, reader: &reader) {
                if case .item(let i, _, let data) = update {
                    #expect(i == issued.count)
                    issued.append(try StepStream.decodeItem(data))
                }
            }
            if index < 3 { #expect(issued.isEmpty) }
        }
        #expect(issued == [.doAction(.click(Spot(0.070, 0.320), .single)),
                           .doAction(.click(Spot(0.135, 0.320), .single))])
        #expect(try PlanDecoder.decode(acc.finish().content).instructions == issued)
    }

    @Test func interruptionDoesNotReleaseANumberOrAnUnfinishedText() throws {
        for raw in [#"{"op":"scroll","lines":2"#, #"{"op":"click","at":[13,3"#, #"{"op":"type_text","text":"半句"#] {
            var reader = StepReader()
            #expect(reader.append(#"{"after":"observe","sequence":false,"steps":["# + raw).isEmpty)
        }
        let lane = StepStream(boundary: Boundary(), remaining: 12, isPrivate: false)
        let winner = UUID()
        let first = Data(#"{"op":"click","at":[200,250]}"#.utf8)
        lane.receive(.item(index: 0, sequence: true, data: first), from: winner)
        #expect(lane.drain().count == 1)
        let delay = Data(#"{"op":"delay","ms":200}"#.utf8)
        lane.receive(.item(index: 1, sequence: true, data: delay), from: winner)
        #expect(lane.drain().isEmpty)
        let next = Data(#"{"op":"type_text","text":"声帆"}"#.utf8)
        lane.receive(.item(index: 2, sequence: true, data: next), from: UUID())
        #expect(lane.drain().isEmpty)
        lane.cancel()
        lane.receive(.item(index: 2, sequence: true, data: next), from: winner)
        #expect(lane.drain().isEmpty)
    }

    @Test func conflictingReplaysAndFinalAnswersAreRejected() throws {
        let events = try StreamFixture.events([StreamFixture.single], chunk: 512)
        var acc = ReplyAccumulator(api: .responses, tools: StreamFixture.tools)
        try acc.accept(event: events[0])
        try acc.accept(event: events[1])
        let changed = events[1].replacingOccurrences(of: "230", with: "235")
        #expect(changed != events[1])
        #expect(throws: SailError.self) { try acc.accept(event: changed) }
        var fresh = ReplyAccumulator(api: .responses, tools: StreamFixture.tools)
        for part in events.dropLast() { try fresh.accept(event: part) }
        let final = try #require(events.last)
        #expect(throws: SailError.self) {
            try fresh.accept(event: final.replacingOccurrences(of: "315", with: "319"))
        }
        #expect(throws: SailError.self) { try fresh.finish() }
    }

    @Test func aRejectedRowClosesDependentCallsWithoutLosingPreviousReceipts() throws {
        func call(_ id: String, _ rows: String) -> ModelReply.Call {
            .init(id: id, name: "act", arguments: #"{"after":"observe","sequence":true,"steps":[\#(rows)]}"#)
        }
        let click = call("a", #"{"op":"tap","at":[120,300],"modifiers":["shift"],"review":true}"#)
        let wait = call("b", #"{"op":"delay","ms":3000}"#)
        let select = call("c", #"{"op":"select","text":"保存"}"#)
        let result = try ToolAssembly.finish([click, wait, select])
        #expect(result.widths == [1, 1, 1])
        #expect(result.issues.isEmpty)
        let plan = try PlanDecoder.decode(result.body)
        #expect(plan.sequence)
        guard case .direct(let first) = plan.instructions.first else {
            Issue.record("缺少首个带修饰键的点击")
            return
        }
        #expect(first.needsPermission)
        #expect(try ToolAssembly.finish([click, wait]).widths == [1, 0])
        #expect(throws: ProposalError.self) { try ToolAssembly.finish([wait, click]) }
        for bad in [
            #"{"op":"delay","ms":3001}"#, #"{"op":"click","at":[700,1100]}"#,
            #"{"op":"hotkey","chord":"return","review":false}"#, #"{"op":"select","text":""}"#,
        ] {
            let stopped = try ToolAssembly.finish([click, wait, call("bad", bad), select])
            #expect(stopped.widths == [1, 0, 0, 0])
            #expect(stopped.issues == ["bad": "invalid_step", "c": "needs_observation"])
        }
        let duplicate = call("dup", #"{"op":"click","op":"tap","at":[300,320]}"#)
        #expect(try ToolAssembly.finish([click, duplicate, select]).issues["dup"] == "invalid_arguments")
    }

    @Test func textBudgetSpansAliasesAndCallBoundaries() throws {
        func input(_ id: String, _ op: String, _ count: Int) -> ModelReply.Call {
            let text = String(repeating: "船", count: count)
            let args = #"{"after":"observe","steps":[{"op":"\#(op)","text":"\#(text)"}]}"#
            return .init(id: id, name: "act", arguments: args)
        }
        let first = input("a", "type_text", 6001)
        let valid = try ToolAssembly.finish([first, input("b", "type", 5999)])
        #expect(valid.widths == [1, 1])
        #expect(valid.issues.isEmpty)
        let overflow = try ToolAssembly.finish([first, input("b", "type", 6000), input("c", "type", 1)])
        #expect(overflow.widths == [1, 0, 0])
        #expect(overflow.issues == ["b": "invalid_step", "c": "needs_observation"])
    }

    @Test(arguments: [1, 12, 512])
    func invalidSealedCallCannotReleaseNextAction(_ chunk: Int) throws {
        // The first row can arrive before a trailing invalid field. A
        // pending delay likewise has no dependent row in that call.
        let click = #"{"op":"click","at":[130,300]}"#
        for first in [
            #"{"after":"observe","steps":[\#(click)],"extra":true}"#,
            #"{"after":"observe","steps":[\#(click)],"after":"observe"}"#,
            #"{"after":"observe","steps":[\#(click),{"op":"delay","ms":100}]}"#,
        ] {
            for order in [[0, 1], [1, 0]] {
                let calls = [first, StreamFixture.single]
                let events = try StreamFixture.events(calls, chunk: chunk, order: order)
                var acc = ReplyAccumulator(api: .responses, tools: StreamFixture.tools)
                var reader = StepReader()
                var issued = [Instruction]()
                for event in events.dropLast() {
                    let delta = try acc.accept(event: event)
                    for update in acc.steps(delta, reader: &reader) {
                        if case .item(_, _, let data) = update {
                            issued.append(try StepStream.decodeItem(data))
                        }
                    }
                }
                #expect(issued.first == .doAction(.click(Spot(0.130, 0.300), .single)))
                #expect(!issued.contains(.doAction(.click(Spot(0.230, 0.315), .single))))
                if !first.contains("delay") {
                    let last = try #require(events.last)
                    #expect(throws: ProposalError.self) { try acc.accept(event: last) }
                    #expect(throws: SailError.self) { try acc.finish() }
                }
            }
        }
    }
}
