import Testing
@testable import SailCore
import MacBridge

@MainActor
struct EntryRoutingTests {
    private func plan(_ mode: DriveMode = .review) -> NavigationPolicy {
        var policy = NavigationPolicy(mode: mode, preferPlanner: true)
        policy.localIntents = true
        policy.stepReview = .selectedMode
        return policy
    }

    private var model: ModelSettings {
        var value = ModelSettings()
        value.enabled = true
        return value
    }

    @Test(arguments: ["请帮我打开日历", "打开备忘录。", "打开 Google Chrome", "切换到 Safari", "启动计算器",
                      "Open Calendar", "请向下滚动三行。", "向上滚动 6 行", "往下滑动两行"])
    func exactStandaloneRequest(_ request: String) throws {
        let names = Applications.liveNames
        #expect(try model.requiresPlanner(for: request, preferPlanner: true))
        for mode in [DriveMode.automatic, .review] {
            #expect(try !model.requiresPlanner(for: request, policy: plan(mode), applications: names))
        }
        #expect(try model.requiresPlanner(for: request, policy: plan(.coach), applications: names))
    }

    @Test(arguments: [
        "打开日历？", "先别打开日历", "如果有空就打开日历", "他说打开日历", "打开第一个结果", "打开这个网页",
        "打开日历不对改成打开备忘录", "打开日历，然后", "打开日历，然后按 Command+N", "打开「日历」",
        "打开日历里面的设置", "打开浏览器搜索明天天气", "打开终端", "打开系统设置", "启动未收录的应用",
        "向下滚动三行？", "向下滚动三行然后点击确认", "向下滚动九十行", "往下", "点击保存", "输入「打开日历」",
        "搜索今天的电影", "请帮我整理日程", "切回我刚才的第一个任务", "按回车", "请删除这条提醒",
    ])
    func keepPlannerForAmbiguousOrOtherActions(_ request: String) throws {
        #expect(try model.requiresPlanner(for: request, policy: plan(), applications: Applications.liveNames))
    }

    @Test func appNameAloneNeverOverridesContext() throws {
        let names = Applications.liveNames
        for app in names {
            for request in ["打开\(app)？", "不要打开\(app)", "打开\(app)，然后点击确认", "输入「打开\(app)」",
                            "打开\(app)搜索图片", "不对，改成打开\(app)"] {
                #expect(try model.requiresPlanner(for: request, policy: plan(), applications: names))
            }
        }
    }

    @Test func preserveCustomInstructionsAndLiveRouting() throws {
        let names = Applications.liveNames
        for request in ["打开备忘录", "向下滚动三行"] {
            var customized = model
            customized.notes = "先说明你的计划"
            #expect(try customized.requiresPlanner(for: request, policy: plan(), applications: names))
            #expect(try model.requiresPlanner(for: request, policy: plan(), applications: nil))
            var offline = ModelSettings.offline()
            offline.enabled = true
            #expect(try offline.requiresPlanner(for: request, policy: plan(), applications: names))
            var policy = plan()
            policy.continuousLive = true
            #expect(try model.requiresPlanner(for: request, policy: policy, applications: names))
            policy = plan()
            policy.visualIntent = true
            #expect(try model.requiresPlanner(for: request, policy: policy, applications: names))
            policy = plan()
            policy.localIntents = false
            #expect(try model.requiresPlanner(for: request, policy: policy, applications: names))
        }
    }
}
