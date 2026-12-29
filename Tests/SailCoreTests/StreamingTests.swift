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
}
