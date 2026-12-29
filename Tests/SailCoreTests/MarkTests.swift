import Testing
@testable import SailCore

struct MarkTests {
    private let near = Patch(0.12, 0.13, 0.08, 0.05)
    private let far = Patch(0.71, 0.77, 0.08, 0.05)

    private func mark(_ request: String, words: [WordBox]) throws -> Pin {
        let plan = try #require(try Commands.parse(request))
        try #require(plan.count == 1)
        let item = try plan[0].resolve(words)
        guard case .paint(let pins, _, _) = item.action, pins.count == 1, let pin = pins.first else {
            throw SailError("预期一处被动标注")
        }
        return pin
    }

    @Test(arguments: [
        ("麻烦你把右边的保存按钮圈出来", "保存", true, PenStyle.ring),
        ("请将左侧的搜索按钮框起来", "搜索", false, PenStyle.box),
        ("帮我找到最下面一行的详情按钮,把它标出来", "详情", true, PenStyle.ring),
        ("帮我找到最下面一行的详情按钮把它标出来", "详情", true, PenStyle.ring),
        ("帮我给左边提交按钮画个圈", "提交", false, PenStyle.ring),
        ("圈出右侧的「保存」按钮", "保存", true, PenStyle.ring),
        ("框出上方搜索按钮", "搜索", false, PenStyle.box),
    ])
    func direction(_ request: String, _ key: String, _ second: Bool, _ style: PenStyle) throws {
        let words = [WordBox(key, far), WordBox(key, near)]
        let pin = try mark(request, words: words)
        #expect(pin.area == (second ? far : near))
        #expect(pin.style == style)
    }

    @Test func exactCaptionWinsAndClicksStayStrict() throws {
        let plain = WordBox("保存", near)
        let literal = WordBox("保存按钮", far)
        #expect(try mark("把「保存」按钮圈一下", words: [plain]).area == near)
        #expect(try mark("圈出保存按钮", words: [plain, literal]).area == far)
        #expect(throws: SailError.self) { try Instruction.locate("保存按钮", .click(.single, [])).resolve([plain]) }
        #expect(throws: SailError.self) { try Instruction.locate("保存按钮", .activate).resolve([plain]) }
        #expect(try Commands.parse("请不要把保存按钮圈出来") == nil)
        #expect(try Commands.parse("把保存按钮点一下") == nil)
    }

    @Test func missingConflictingOrOverlappingTargetsAreNotGuesses() throws {
        let left = WordBox("同意", near)
        let request = "把右边的同意按钮圈出来"
        #expect(throws: SailError.self) { try mark(request, words: [left]) }
        let adjacent = WordBox("同意", Patch(0.129, 0.7, 0.08, 0.05))
        #expect(throws: SailError.self) { try mark(request, words: [left, adjacent]) }
        let conflict = WordBox("不同意", far)
        #expect(throws: SailError.self) { try mark(request, words: [left, WordBox("同意", far), conflict]) }
        #expect(throws: SailError.self) { try mark(request, words: [left, conflict]) }
        #expect(throws: SailError.self) { try mark("圈出同意按钮", words: [left, WordBox("同意", far)]) }
    }
}
