import Foundation
import Testing
@testable import SailCore

struct CommandTests {
    @Test func simpleActions() throws {
        #expect(try Commands.parse("请帮我打开日历") == [.doAction(.launch("日历"))])
        #expect(try Commands.parse("请向下滚动三行") == [.doAction(.scroll(-3, nil))])
        #expect(try Commands.parse("请点击搜索框") == [.locate("搜索框", .click(.single, []))])
        #expect(try Commands.parse("点按第一个搜索结果") == nil)
    }

    @Test func wholeRequestOrNothing() throws {
        let steps = try Commands.parse("打开备忘录，然后按 Command+N，然后输入「请先暂停，然后点击删除」")
        #expect(steps == [.doAction(.launch("备忘录")), .doAction(.key(try Chord("cmd+n"))),
                          .doAction(.text("请先暂停，然后点击删除"))])
        #expect(try Commands.parse("打开日历，然后分析这周的安排") == nil)
        #expect(try Commands.parse("打开备忘录，然后输入「没说完") == nil)
        #expect(try Commands.parse("请打开备忘录不对改成打开日历") == [.doAction(.launch("日历"))])
    }

    @Test func speechHasAnExplicitPayload() throws {
        let form = try #require(SpokenForm("点击搜索框，然后输入声帆，最后点击查询"))
        #expect(form.steps == [.locate("搜索框", .click(.single, [])), .doAction(.text("声帆")),
                               .locate("查询", .click(.single, []))])
        #expect(SpokenForm.needsReview("点击搜索框然后输入声帆然后点击"))
        #expect(SpokenStepReview.answer("确认这一步") == .confirm)
        #expect(SpokenStepReview.answer("确认这一步吗？") == nil)
        #expect(SpokenStepReview.answer("不要执行") == .refuse)
    }

    @Test func exactDirectionalAndConflictingReadings() throws {
        let left = WordBox("同意", Patch(0.08, 0.5, 0.12, 0.04))
        let right = WordBox("同意", Patch(0.67, 0.5, 0.12, 0.04))
        let crop = WordBox("不同意", Patch(0.02, 0.5, 0.18, 0.04))
        #expect(try WordLocator.locate("右边的「同意」", in: [left, right]) == right)
        #expect(throws: SailError.self) { try WordLocator.locate("同意", in: [left, right]) }
        #expect(throws: SailError.self) { try WordLocator.locate("同意", in: [left, crop]) }
        #expect(throws: SailError.self) { try WordLocator.locate("同意", in: [crop]) }
        #expect(throws: SailError.self) { try WordLocator.locate("右边的同意", in: [left]) }
    }
}
