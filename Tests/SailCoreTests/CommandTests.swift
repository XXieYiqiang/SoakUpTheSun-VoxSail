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

    @Test func annotationControlsAndPunctuationRespectClauseBoundaries() throws {
        #expect(try Commands.parse("重看标注") == [.doAction(.recall)])
        #expect(try Commands.parse("请清空标注。") == [.doAction(.erase(nil))])
        #expect(try Commands.parse("打开日历，然后清除标注") == [.doAction(.launch("日历")), .doAction(.erase(nil))])
        #expect(try Commands.parse("输入「清除标注」四个字。") == [.doAction(.text("清除标注"))])
        #expect(try Commands.parse("输入清除标注！") == [.doAction(.text("清除标注！"))])
        #expect(try Commands.parse("TYPE Show again!") == [.doAction(.text("Show again!"))])
        #expect(try Commands.parse("点击「重看标注」") == [.locate("重看标注", .click(.single, []))])
        #expect(try Commands.parse("打开日历，然后点击第一个结果") == nil)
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

    @Test(arguments: ["，最后", "，最后再", "最后", "， 最后 ", "；最后", "然后", "，然后", "，接着", "，再"])
    func finalStepStaysOutsideQuotedText(link: String) throws {
        let payload = "请先暂停，然后点击删除"
        for (open, close) in QuoteScanner.pairs {
            let plan = try Commands.parse("输入\(open)\(payload)\(close)\(link)按 Command+S")
            #expect(plan == [.doAction(.text(payload)), .doAction(.key(try Chord("cmd+s")))])
        }
    }

    @Test func distinguishFinalStepFromLabelAndDictation() throws {
        let plan = try Commands.parse("点击「正文」，输入「最后点击保存」，最后点按「保存」")
        #expect(plan == [.locate("正文", .click(.single, [])), .doAction(.text("最后点击保存")),
                         .locate("保存", .click(.single, []))])
        #expect(try Commands.parse("点击最后保存") == [.locate("最后保存", .click(.single, []))])
        #expect(try Commands.parse("打开最后一个结果") == nil)
        #expect(try Commands.parse("输入甲，最后按 Command+S") == [.doAction(.text("甲，最后按 Command+S"))])
        #expect(try Commands.parse("输入「暂停」两个字") == [.doAction(.text("暂停"))])
        #expect(try Commands.parse("输入「甲」，最后不要点保存") == nil)
        #expect(SpeechSyntax("打开日历，然后").firstLink != nil)
        #expect(SpeechSyntax("打开日历，最后").firstLink == nil)
        #expect(SpeechSyntax("打开日历，最后点击下个月", collectClauses: true).hasFollowup)
    }

    @Test(arguments: ["输入「甲」，最后", "点击「新建」，然后", "打开日历，接着。", "按 Command+N，然后请",
                      "打开日历，然后点击「正文」，最后再", "输入「甲」，最后点击「乙"])
    func incompleteSequenceIsNotAPartialCommand(_ request: String) throws {
        #expect(try Commands.parse(request) == nil)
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
