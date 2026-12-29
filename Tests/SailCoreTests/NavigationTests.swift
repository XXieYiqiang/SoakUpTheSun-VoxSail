import Foundation
import Testing
@testable import SailCore

@MainActor
struct NavigationTests {
    private func wait(_ nav: Navigator, for phase: TravelPhase) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while nav.phase != phase {
            guard ContinuousClock.now < deadline, nav.phase != .failed, nav.phase != .stopped,
                  nav.phase != .finished else {
                throw SailError("等待\(phase.title)时进入\(nav.phase.title)，\(nav.status)")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func policy(_ mode: DriveMode = .automatic, preferPlanner: Bool = false) -> NavigationPolicy {
        var policy = NavigationPolicy(mode: mode, pace: .brisk, preferPlanner: preferPlanner, keepPictures: false)
        policy.stepReview = .selectedMode
        return policy
    }

    @Test(arguments: PracticeLesson.all)
    func notebook(_ lesson: PracticeLesson) async throws {
        let surface = PracticeSurface()
        let nav = Navigator(surface: surface)
        defer { nav.stop() }
        nav.start(lesson.instruction, policy: policy(lesson.mode))
        let steps = try #require(try Commands.parse(lesson.instruction))
        if lesson.mode != .automatic {
            for _ in steps {
                try await wait(nav, for: lesson.mode == .coach ? .guiding : .approval)
                let prompt = try #require(nav.checkpoint)
                nav.accept(id: UUID())
                #expect(nav.checkpoint?.id == prompt.id)
                #expect(surface.sent == 0)
                if lesson.mode == .coach {
                    let label = try #require(prompt.item.target)
                    let point = PracticeSurface.display.position(surface.box(label).center)
                    try surface.activate(label)
                    nav.userInput(.tap(point))
                    // The coach advances after observing the human's action.
                    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                    while nav.checkpoint?.id == prompt.id {
                        guard ContinuousClock.now < deadline else { throw SailError(nav.status) }
                        try await Task.sleep(for: .milliseconds(10))
                    }
                } else {
                    nav.accept(id: prompt.id)
                }
            }
        }
        try await wait(nav, for: .finished)
        switch lesson.id {
        case 1: #expect(surface.entries.filter { $0.title == "周六去灯塔看日落" }.count == 1)
        case 2:
            #expect(surface.entries.first { $0.title == "出海清单" }?.starred == true)
            #expect(surface.page == .list)
        case 3: #expect(surface.entries.first { $0.title == "码头集合点" }?.archived == true)
        case 4: #expect(nav.ink.visible.contains { $0.pin.caption == "出发前检查装备" })
        case 5: #expect(surface.sent == 1)
        default: Issue.record("新练习需要断言实际效果")
        }
    }

    @Test func switchingTasksNeverReplaysText() async throws {
        let demo = RelayPractice()
        defer { demo.stop() }
        for index in 0..<3 {
            demo.begin(index)
            try await wait(demo.nav, for: .approval)
            #expect(demo.current == index)
        }
        let second = try #require(demo.parked(1))
        try demo.nav.nameTask(second.id, "采购")
        for request in ["", "回到最初的任务", "返回名为采购的任务"] {
            if !request.isEmpty { demo.resume(request) }
            try await wait(demo.nav, for: .approval)
            let prompt = try #require(demo.nav.checkpoint)
            demo.confirm(prompt.id)
            try await wait(demo.nav, for: .finished)
        }
        #expect(demo.complete)
        #expect(demo.path == ["A", "B", "C", "A", "B"])
    }

    @Test(arguments: [DriveMode.automatic, .review])
    func spokenFormHonorsTheSelectedMode(_ mode: DriveMode) async throws {
        let desk = SpokenNotebook()
        let nav = Navigator(surface: desk)
        defer { nav.stop() }
        nav.start("点击新建手记，然后输入周六看日落，最后点击保存", policy: policy(mode), spoken: true)
        if mode == .review {
            for i in 0..<3 {
                try await wait(nav, for: .approval)
                #expect(desk.actions.count == i)
                let prompt = try #require(nav.checkpoint)
                nav.accept(id: prompt.id)
            }
        }
        try await wait(nav, for: .finished)
        #expect(desk.actions.count == 3)
        #expect(desk.notebook.entries.filter { $0.title == "周六看日落" }.count == 1)
    }

    @Test func editedSpokenValueIsNotSubmittedOnConfirmation() async throws {
        let desk = SpokenNotebook()
        let nav = Navigator(surface: desk)
        defer { nav.stop() }
        nav.start("点击新建手记，然后输入周六看日落，最后点击保存", policy: policy(.review), spoken: true)
        for i in 0..<3 {
            try await wait(nav, for: .approval)
            let prompt = try #require(nav.checkpoint)
            // Same cursor offset, different contents. The final OCR check must notice.
            if i == 2 { desk.notebook.draft = "周日看日落" }
            nav.accept(id: prompt.id)
        }
        try await wait(nav, for: .failed)
        #expect(desk.actions.count == 2)
        #expect(desk.notebook.page == .editor)
        #expect(desk.notebook.draft == "周日看日落")
    }

    @Test(arguments: [true, false])
    func rejectChangedOrClosedDraft(changed: Bool) async throws {
        let demo = RelayPractice()
        defer { demo.stop() }
        demo.begin(0)
        try await wait(demo.nav, for: .approval)
        let original = try #require(demo.nav.checkpoint)
        demo.park()
        if changed { demo.change(0) } else { demo.close(0) }
        demo.resumeCard(0)
        try await wait(demo.nav, for: .failed)
        demo.confirm(original.id)
        #expect(demo.cards[0].saved.isEmpty)
        #expect(demo.cards[0].written == 1)
    }

    @Test func modelActionRequiresFreshObservation() async throws {
        let surface = PracticeSurface()
        let nav = Navigator(surface: surface)
        defer { nav.stop() }
        let model = ScriptedPlanner([
            #"{"after":"observe","steps":[{"op":"select","text":"新建手记"}]}"#,
            #"{"after":"complete","steps":[{"op":"say","text":"已看到正文"}]}"#,
        ])
        nav.start("帮我进入手记编辑页面", policy: policy(preferPlanner: true), planner: model)
        try await wait(nav, for: .finished)
        try #require(model.readings.count == 2)
        #expect(model.readings[0].contains("新建手记"))
        #expect(model.readings[1].contains("正文"))
        #expect(surface.page == .editor)
    }

    @Test(arguments: [DriveMode.automatic, .review], [true, false])
    func shortcutKeepsModeAndResult(_ mode: DriveMode, _ local: Bool) async throws {
        let surface = PracticeSurface()
        try surface.activate("出海清单")
        let nav = Navigator(surface: surface)
        defer { nav.stop() }
        var settings = ModelSettings()
        settings.enabled = true
        var config = policy(mode, preferPlanner: true)
        config.localIntents = true
        let model = ScriptedPlanner([
            #"{"after":"observe","steps":[{"op":"open","app":"备忘录"}]}"#,
            #"{"after":"complete","steps":[{"op":"say","text":"已回到列表"}]}"#,
        ])
        let request = "请打开备忘录"
        let needsService = try settings.requiresPlanner(
            for: request, policy: config, applications: local ? ["备忘录"] : nil)
        nav.start(request, policy: config, planner: needsService ? model : nil)
        if mode == .review {
            try await wait(nav, for: .approval)
            let prompt = try #require(nav.checkpoint)
            #expect(surface.page == .editor)
            #expect(prompt.item.action == .launch("备忘录"))
            nav.accept(id: prompt.id)
        }
        try await wait(nav, for: .finished)
        #expect(surface.page == .list)
        #expect(model.delivered == (local ? 0 : 2))
    }

    @Test func rejectUnrequestedSend() async throws {
        let surface = PracticeSurface()
        try surface.activate("灯塔日落")
        try surface.activate("分享")
        let nav = Navigator(surface: surface)
        defer { nav.stop() }
        let model = ScriptedPlanner([#"{"after":"observe","steps":[{"op":"select","text":"模拟发送"}]}"#])
        nav.start("查看有哪些按钮", policy: policy(preferPlanner: true), planner: model)
        try await wait(nav, for: .failed)
        #expect(model.readings.count == 1)
        #expect(surface.sent == 0)
    }

    @Test func cancelledPlanCannotEnterAnotherTask() async throws {
        let surface = PracticeSurface()
        let nav = Navigator(surface: surface)
        let model = ScriptedPlanner([#"{"after":"observe","steps":[{"op":"select","text":"新建手记"}]}"#])
        model.hold = true
        defer {
            nav.stop()
            model.release()
        }
        nav.start("帮我进入编辑页面", policy: policy(preferPlanner: true), planner: model)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while model.readings.isEmpty {
            guard ContinuousClock.now < deadline else { throw SailError(nav.status) }
            try await Task.sleep(for: .milliseconds(10))
        }
        nav.stop()
        nav.start("点击「出海清单」", policy: policy(.review))
        try await wait(nav, for: .approval)
        let checkpoint = try #require(nav.checkpoint)
        model.release()
        nav.accept(id: checkpoint.id)
        try await wait(nav, for: .finished)
        #expect(surface.selected?.title == "出海清单")
        #expect(model.delivered == 1)
    }
}

/// Give the simulated editor a measurable insertion point and field bounds,
/// as required by spoken form verification. No accessibility API is used.
@MainActor private final class SpokenNotebook: TextCursorChecking {
    let notebook = PracticeSurface()
    let rehearsal = true
    var actions = [SailAction]()
    func prepare() async throws { try await notebook.prepare() }
    func releaseInputs() { notebook.releaseInputs() }
    func insertionAtEnd(ofUTF16 count: Int, in focus: Focus) -> Bool {
        notebook.page == .editor && focus.field == "文章" && notebook.draft.utf16.count == count
    }
    func observe(_ need: CaptureNeed, displayID: UInt32?) async throws -> Snapshot {
        let view = try await notebook.observe(need, displayID: displayID)
        guard notebook.page == .editor else { return view }
        var focus = view.focus
        focus.textFocus = true
        focus.editorArea = .bounds(notebook.box("正文").rect(in: view.monitor.bounds))
        return Snapshot(monitor: view.monitor, focus: focus, words: view.words.filter { $0.text != "正文" },
                        mouse: view.mouse)
    }
    func perform(_ item: PlanItem, verified: Snapshot, progress: @escaping @MainActor (Int) -> Void) async throws {
        actions.append(item.action)
        try await notebook.perform(item, verified: verified, progress: progress)
    }
}

/// Codex-authored example replies exercise the production decoder and planner interface.
/// Only the practice notebook is visible to the planner. No cloud credentials are used.
@MainActor
private final class ScriptedPlanner: ScreenPlanner {
    let replies: [String]
    var readings = [[String]]()
    var hold = false
    var delivered = 0
    private var blocked: CheckedContinuation<Void, Never>?
    init(_ replies: [String]) { self.replies = replies }

    func release() {
        blocked?.resume()
        blocked = nil
    }

    func propose(_ context: PlanningContext, preview: @escaping @MainActor (PlanProgress) -> Void) async throws -> Proposal {
        let index = readings.count
        readings.append(context.scene.words.map(\.text))
        guard replies.indices.contains(index) else { throw SailError("缺少对应步骤的模拟回复") }
        if hold { await withCheckedContinuation { blocked = $0 } }
        delivered += 1
        return try PlanDecoder.decode(replies[index])
    }
}
