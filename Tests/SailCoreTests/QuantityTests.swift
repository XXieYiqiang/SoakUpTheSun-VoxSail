import Testing
@testable import SailCore

struct QuantityTests {
    @Test func canonicalChineseNumbers() throws {
        let digits = Array("零一二三四五六七八九")
        for n in 1...99 {
            let tens = n < 10 ? "" : (n < 20 ? "十" : String(digits[n / 10]) + "十")
            let chinese = tens + (n % 10 == 0 ? "" : String(digits[n % 10]))
            #expect(Commands.count(chinese) == n)
            #expect(try Commands.parse("向下滚动\(chinese)行") == [.doAction(.scroll(-n, nil))])
            #expect(try Commands.parse("向上滚动\(n)行") == [.doAction(.scroll(n, nil))])
        }
        #expect(Commands.count("一十二") == 12)
        #expect(Commands.count("两") == 2)
        #expect(Commands.count("零") == 0)
        #expect(try Commands.parse("向下滚动两页") == [.doAction(.scroll(-28, nil))])
        #expect(NavigationPolicy.requestedTabClosures("关闭两个标签页") == 2)
        #expect(NavigationPolicy.requestedTabClosures("关闭十二个标签页") == 12)
    }

    @Test(arguments: ["两十", "十两", "二十两", "零十", "零十九", "十零", "一十零",
                      "两十二", "十十", "3十", "十4", "A十", "十B", " +1", "-2", ""])
    func noImplicitDigits(_ number: String) throws {
        #expect(Commands.count(number) == nil)
        if !number.isEmpty {
            #expect(try Commands.parse("向下滚动\(number)行") == nil)
            #expect(try Commands.parse("打开日历，然后向上滚动\(number)行") == nil)
            #expect(NavigationPolicy.requestedTabClosures("关闭\(number)个标签页") <= 1)
        }
    }

    @Test(arguments: ["两十", "十零", "零十九", "3十", "一百", "1234"])
    func malformedLaterCountCannotInheritAnEarlierAmount(_ quantity: String) {
        #expect(NavigationPolicy.requestedTabClosures("关闭四个标签页，然后关闭\(quantity)个标签页") <= 1)
    }
}
