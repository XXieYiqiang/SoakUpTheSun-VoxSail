import Testing
@testable import SailCore

struct WordLocatorTests {
    private let button = Patch(0.52, 0.5, 0.1, 0.05)

    @Test(arguments: [
        ("同意", "不同意"), ("允许", "不允许"), ("允許", "別允許"), ("保存", "无法保存"), ("儲存", "無法儲存"),
        ("上传", "严禁上传"), ("发送", "暂缓发送"), ("绑定", "解除绑定"), ("订阅", "取消订阅"),
        ("Agree", "Disagree"), ("Install", "Uninstall"), ("Select", "Deselect"), ("Subscribe", "Unsubscribe"),
        ("Connect", "Disconnect"), ("Enable", "Do not enable"), ("Mute", "Unmute"), ("Lock", "Unlock"),
        ("Share", "Un-share"), ("Approve", "Disapprove"), ("Allow", "Disallow"), ("Access", "Revoke access"),
        ("Install", "Please uninstall"), ("Share", "Un share"), ("Mute", "Un‑mute"), ("批准", "謝絕批准"),
    ])
    func rejectOppositeAction(_ requested: String, _ opposite: String) throws {
        let crop = WordBox(requested, button)
        let full = WordBox(opposite, Patch(0.42, 0.5, 0.2, 0.05))
        #expect(throws: SailError.self) { try WordLocator.locate(requested, in: [full]) }
        for partial in [true, false] {
            #expect(throws: SailError.self) { try WordLocator.locate(requested, in: [crop, full], partial: partial) }
        }
        // An explicit request for the full label is unambiguous.
        #expect(try WordLocator.locate(opposite, in: [full, crop]) == full)
        let separate = WordBox(requested, Patch(0.75, 0.5, 0.12, 0.05))
        #expect(try WordLocator.locate(requested, in: [separate, full]) == separate)
    }

    @Test func duplicateReadingsPreserveReviewRegardlessOfOrder() throws {
        let a = WordBox("保存", button)
        let b = WordBox("保存", Patch(0.521, 0.5, 0.1, 0.05), requiresReview: true)
        for words in [[a, b], [b, a]] {
            #expect(try WordLocator.locate("保存", in: words).requiresReview)
            #expect(try Instruction.locate("保存", .click(.single, [])).resolve(words).needsPermission)
        }
    }

    @Test func legitimatePartialLabelsStillMatch() throws {
        for (name, label) in [("保存", "保存(&S)"), ("选择", "选择文件"), ("保存", "立即保存"),
                              ("Next", "Next step"), ("文件", "文件(F)"), ("网络", "无线网络")] {
            let expected = WordBox(label, button)
            #expect(try WordLocator.locate(name, in: [expected]) == expected)
            #expect(throws: SailError.self) { try WordLocator.locate(name, in: [expected], partial: false) }
        }
    }
}
