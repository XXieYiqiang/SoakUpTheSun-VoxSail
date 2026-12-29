import Testing
@testable import SailCore

struct DictationTests {
    @Test(arguments: ["输入", "写入", "键入", "打字", "输入文字", "TyPe "])
    func exactQuotedLength(_ verb: String) throws {
        for (open, close) in QuoteScanner.pairs {
            let value = "声帆👩🏻‍💻"
            let step = Instruction.doAction(.text(value))
            let quoted = "\(verb)：\(open)\(value)\(close)"
            #expect(try Commands.parse(quoted + "三个字。") == [step])
            #expect(try Commands.parse(quoted + " 3 个 字 ") == [step])
            #expect(throws: SailError.self) { try Commands.parse(quoted + "两个字") }
            #expect(throws: SailError.self) { try Commands.parse(quoted + "四个字，然后按回车") }
        }
    }

    @Test func nestedAndVerbatim() throws {
        for value in ["不要点击「保存」", "I’m here, don't stop", "  前后空格  ", "‘再来’", "两\n行", "e\u{301}", "🇨🇳"] {
            let goal = "输入「\(value)」\(value.count)个字，然后按 Tab"
            #expect(try Commands.parse(goal) == [.doAction(.text(value)), .doAction(.key(try Chord("tab")))])
        }
        #expect(try Commands.parse("type 'don't click, then stop'") == [.doAction(.text("don't click, then stop"))])
        #expect(try Commands.parse("Type ‘don’t click, then stop’") == [.doAction(.text("don’t click, then stop"))])
        #expect(try Commands.parse("输入「别按回车」四个字，最后按回车") ==
                [.doAction(.text("别按回车")), .doAction(.key(try Chord("return")))])
        #expect(try Commands.parse("输入口令「你好」三个字") == [.doAction(.text("口令「你好」三个字"))])
        #expect(try Commands.parse("输入打字，最后按回车") == [.doAction(.text("打字，最后按回车"))])
        #expect(try Commands.parse("输入「未说完") == nil)
    }

    @Test(arguments: ["type 'don't 然后停止'", "Type ‘don’t，暂停’", "输入「听到『不对』不要停」"])
    func quotedControlStaysLiteralInLiveSpeech(_ words: String) {
        let syntax = SpeechSyntax(words, collectClauses: true)
        #expect(!syntax.incompleteQuote)
        #expect(!syntax.hasFollowup)
        #expect(syntax.clauses == [words])
        #expect(syntax.brake == nil)
        #expect(!ConversationCue.cutsLiveInput(words))
    }

    @Test(arguments: ["「甲」和「乙」", "「甲」「乙」", "「你好」按回车", "「你好」再点保存", "「你好」3个字",
                      "「一二三四五六七八九十」A十个字", "「你好」第2个字", "「明天」先不要提交", "\"abc\" or \"def\""])
    func ambiguousSuffixBlocksTheEntirePlan(_ ambiguous: String) {
        #expect(throws: SailError.self) { try Commands.parse("输入" + ambiguous) }
        #expect(throws: SailError.self) { try Commands.parse("点击正文，然后输入" + ambiguous + "，然后点击保存") }
    }
}
