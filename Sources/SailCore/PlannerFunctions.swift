import Foundation

extension PlannerCapabilities {
    /// Function signatures contain only static information. A menu is scoped
    /// to the current turn and cannot retain text, screen contents or handles.
    struct Function: Sendable {
        let name: String
        let action: PlannerAction
        let purpose: String
        let parameters: [String: Parameter]
        let label: String?

        init(_ name: String, _ action: PlannerAction, _ purpose: String, _ parameters: [String: Parameter],
             label: String? = nil) {
            self.name = name
            self.action = action
            self.purpose = purpose
            self.parameters = parameters
            self.label = label
        }

        var previewOperation: String? {
            switch action {
            case .draw, .locate, .finding: return canonical[action]
            default: return nil
            }
        }

        func offered(in scope: PlannerTools.Scope, marks: Bool, workspace: WorkspaceTools) -> Bool {
            switch scope {
            case .screen, .history:
                if let required = action.workspace { return workspace.contains(required) }
                switch action {
                case .adjustMark, .erase: return marks
                case .history: return scope == .history
                default: return true
                }
            case .review:
                return action == .finish || marks && (action == .adjustMark || action == .erase)
            case .tidy:
                return action == .finish || marks && action == .erase
            case .position:
                return [.batch, .detail, .wait, .ask].contains(action)
            case .inspect:
                return [.locate, .draw, .finding, .finish, .detail, .wait].contains(action)
            }
        }

        func signature(in scope: PlannerTools.Scope) -> [String: Parameter] {
            if action == .batch, scope == .position { return ["after": .observe, "steps": .steps] }
            return parameters
        }

        func definition(in scope: PlannerTools.Scope = .screen, direct: Bool = false, redirect: Bool = false) -> PlannerTools.Map {
            let description: String
            switch (action, scope) {
            case (.batch, .position): description = "只执行一个定位步骤，随后重新观察。"
            case (.wait, .position), (.wait, .inspect): description = "用 screen 等待画面更新。"
            default: description = purpose
            }
            return PlannerTools.tool(name, description, signature(in: scope).mapValues { $0.schema(scope, direct: direct, redirect:redirect) })
        }
    }

    static let functions: [Function] = [
        .init("act", .batch, "操作当前电脑。按顺序给出同一窗口内的键鼠动作，随后观察。",
              ["after": .observe, "sequence": .flag, "steps": .steps, "memo": .text, "title": .text], label: "操作"),
        .init("point_out", .locate, "圈出唯一目标或比较结果。text 填简短依据供记录，不点击。",
              ["rect": .rect, "text": .nonempty(140)], label: "单项画圈"),
        .init("draw", .draw, "圈选多个目标、连线或添加标签。每项使用不同 id。", ["pins": .pins], label: "绘制标注"),
        .init("look_closer", .detail, "放大指定区域核实密集控件或小字。", ["rect": .rect], label: "局部放大"),
        .init("wait", .wait, "screen 等画面更新，user 等用户补充，step 等用户亲手完成当前步骤。",
              ["for": .waitFor], label: "等待"),
        .init("ask", .ask, "缺少关键信息时请用户补充。", ["text": .text], label: "询问"),
        .init("reply", .finding, "answer 用于问答或中间说明。satisfied 仅在目标状态已满足且无需新动作时给出可见依据。blocked 说明具体阻碍。后两种填 finished=true。位置样式无要求填 null。",
              ["text": .nonempty(140), "outcome": .replyOutcome, "finished": .flag, "at": .nullable(.point), "ink": .nullable(.ink),
               "size": .nullable(.size), "background": .nullable(.plate), "life": .nullable(.life)], label: "回答"),
        .init("done", .finish, "本轮操作有回执且全部要求已完成，或复核标注无需修改。", [:], label: "完成"),
        .init("task", .nameTask, "为当前任务命名，null 撤销名称。不会切换任务。", ["name": .taskName]),
        .init("take_note", .takeNote, "记录跨页事实或进度，不含凭证或计划中的动作。", ["text": .note]),
        .init("adjust_annotation", .adjustMark, "修改一项已有标注。移动中心、编辑文字或调外观三选一。文字用 whole 整段替换或 append 追加，line 填 null。insert 在指定行前插入，replace 改该行，remove 删该行且 caption 填空串。行号从 1 开始。外观中 null 保持原值。",
              ["id": .nonempty(60), "change": .markChange], label: "调整标注"),
        .init("erase", .erase, "清除指定标注。", ["id": .nonempty(60)]),
        .init("look_back", .history, "按已有页码回看，不能用旧图定位。", ["pages": .pages], label: "回看"),
        .init("press_control", .activateControl, "单击唯一可见的按钮、链接或菜单项。label 用完整原文。重名、图标、双击或组合动作改用 act。",
              ["label": .nonempty(100)], label: "选择控件"),
        .init("navigate_tab", .navigateTab, "操作前台浏览器的标签页、窗口、地址栏或查找框。new_window 新建普通浏览器窗口，new_tab 只增加标签页。不输入或提交内容。结合本轮口语、补充和指代判断关页意图，close_tab 一次只关当前页。未指定数量只关一次。按序号关闭多页时，按原顺序从右往左选中目标再关，每次先看新画面并核对剩余目标，避免序号左移造成误关。",
              ["operation": .navigation], label: "操作浏览器"),
        .init("manage_workspace", .manageWorkspace, "用系统接口执行用户已指定的应用退出、隐藏或窗口操作，并核对结果。优先于反复点击菜单和等待。不能用来关闭标签页。", [:], label: "管理应用与窗口"),
        .init("switch_window", .switchWindow, "按用户要求切到本屏幕同一应用的上一个窗口，切换后重新看屏。", [:], label: "切换窗口")
    ]
    static let functionByName = Dictionary(uniqueKeysWithValues: functions.map { ($0.name, $0) })
    static let functionByAction = Dictionary(uniqueKeysWithValues: functions.map { ($0.action, $0) })

    static func offered(_ scope: PlannerTools.Scope, marks: Bool, workspace: WorkspaceTools = []) -> [Function] {
        functions.filter { $0.offered(in: scope, marks: marks, workspace: workspace) }
    }

    // Immutable definitions share their nested schemas across menus. Only
    // act and wait have restricted signatures in the narrow visual routes.
    private static let normalDefinitions = Dictionary(uniqueKeysWithValues: functions.map { ($0.name, $0.definition()) })
    private static let positionAct = functionByAction[.batch]?.definition(in: .position)
    private static func openingAct(direct: Bool) -> PlannerTools.Map? {
        guard let action = functionByAction[.batch] else { return nil }
        let gestures = desktopSteps.filter { !$0.actions.contains(where: \.isAside) }
        let steps:PlannerTools.Map = ["type":"array", "minItems":1, "maxItems":1,
            "items":["anyOf":gestures.compactMap { $0.definition(.screen,direct:direct) }]]
        var fields:PlannerTools.Map = ["steps":steps]
        if !direct {
            fields["after"] = Parameter.observe.schema(.screen)
            fields["sequence"] = ["type":"boolean", "enum":[false]] as PlannerTools.Map
        }
        return PlannerTools.tool(action.name, "执行一个已明确的首步，随后观察。", fields)
    }
    private static let screenWait = functionByAction[.wait]?.definition(in: .inspect)

    static func definitions(_ scope: PlannerTools.Scope, marks: Bool, workspace: WorkspaceTools = [],
                            openingOnly: Bool = false, direct: Bool = false, redirect: Bool = false) -> [PlannerTools.Map] {
        functions.compactMap { function in
            guard function.offered(in: scope, marks: marks, workspace: workspace) else { return nil }
            if openingOnly && (scope == .screen || scope == .history) {
                if function.action.isAside { return nil }
                if function.action == .batch { return openingAct(direct: direct) }
            }
            if redirect && function.action == .wait { return nil }
            if direct {
                switch function.action {
                case .ask: return nil
                case .wait: return screenWait
                case .batch where scope == .screen || scope == .history:
                    // The tool always observes after its last row. Derive
                    // sequencing from the validated actions. Bookkeeping
                    // uses its own optional calls and cannot delay step one.
                    return PlannerTools.tool(function.name,function.purpose,[
                        "steps":Parameter.steps.schema(scope,direct:true,redirect:redirect)])
                case .batch: return function.definition(in:scope,direct:true,redirect:redirect)
                default: break
                }
            }
            switch (function.action, scope) {
            case (.batch, .position): return positionAct
            case (.wait, .position), (.wait, .inspect): return screenWait
            default: return normalDefinitions[function.name]
            }
        }
    }

    /// Both compact position turns and full desktop turns derive their
    /// allowed act rows from the same action names and parameter types.
    struct Variant: Sendable {
        let actions: [PlannerAction]
        let fields: [String: Parameter]

        init(_ actions: [PlannerAction], _ fields: [String: Parameter] = [:]) {
            self.actions = actions
            self.fields = fields
        }

        var names: [String] {
            actions.compactMap { canonical[$0] ?? functionByAction[$0]?.name }
        }

        // A batch may contain the same interactions as a top-level tool.
        // Filter individual operations, since type/select share a row with handoff.
        func definition(_ scope: PlannerTools.Scope, direct: Bool) -> PlannerTools.Map? {
            let allowed = direct ? Variant(actions.filter { $0 != .ask && $0 != .handoff }).names : names
            guard !allowed.isEmpty else { return nil }
            var properties = fields.mapValues { $0.schema(scope, direct: direct) }
            properties["op"] = ["type": "string", "enum": allowed]
            return PlannerTools.object(properties)
        }
    }

    private static let sharedSteps: [Variant] = [
        .init([.scroll(.up), .scroll(.down)], ["at": .point, "lines": .lines]),
        .init([.detail]), .init([.ask], ["text": .text]),
        .init([.watch], ["seconds": .seconds])
    ]
    static let positionSteps: [Variant] = [
        .init([.click(.single), .click(.double)], ["at": .point])
    ] + sharedSteps
    static let desktopSteps: [Variant] = [
        // Ordinary click rows have the same ordered contract as position
        // mode. A context menu or a hover is never a position-mode click.
        .init([.click(.single), .click(.double)], ["at": .point]),
        .init([.click(.secondary), .hover], ["at": .point])
    ] + sharedSteps + [
        .init([.drag], ["at": .point, "end": .point]),
        .init([.shortcut, .sustain], ["chord": .nonempty(90)]),
        .init([.type, .select, .handoff], ["text": .text]),
        .init([.launch], ["app": .nonempty(70)]),
        .init([.delay], ["ms": .delay]), .init([.wait], ["for": .waitFor]),
        .init([.nameTask], ["name": .taskName]), .init([.takeNote], ["text": .note]),
        .init([.hold], ["chord": .nonempty(90), "ms": .duration]),
        .init([.hold], ["at": .point, "kind": .button, "ms": .duration]),
        .init([.sustain], ["at": .point, "kind": .button]), .init([.release]),
        .init([.tap], ["at": .point, "modifiers": .modifiers])
    ]
}

extension PlannerCapabilities {
    /// Compile provider JSON only when building a menu. Every offered object,
    /// including nested variants, is closed and requires all its properties.
    enum Parameter: Sendable {
        case text, flag, nonempty(Int), taskName, note, caption, line, navigation, replyOutcome
        case observe, steps, waitFor, lines, seconds, delay, duration, button, modifiers
        case point, rect, pages, pins, ink, size, plate, life, markChange
        indirect case nullable(Parameter)

        func schema(_ scope: PlannerTools.Scope, direct: Bool = false, redirect: Bool = false) -> PlannerTools.Map {
            typealias Map = PlannerTools.Map
            func integer(_ min: Int, _ max: Int) -> Map { ["type": "integer", "minimum": min, "maximum": max] }
            func choices(_ values: [String]) -> Map { ["type": "string", "enum": values] }
            func array(_ item: Map, _ min: Int, _ max: Int) -> Map {
                ["type": "array", "items": item, "minItems": min, "maxItems": max]
            }
            switch self {
            case .text: return ["type": "string"]
            case .flag: return ["type": "boolean"]
            case .nonempty(let max): return ["type": "string", "minLength": 1, "maxLength": max]
            case .taskName: return ["type": ["string", "null"], "maxLength": 42]
            case .note: return ["type": "string", "maxLength": 600]
            case .caption: return ["type": "string", "maxLength": 500]
            case .line: return integer(1, 500)
            case .navigation: return choices(BrowserNavigation.allCases.map(\.rawValue))
            case .replyOutcome: return choices(ReplyOutcome.allCases.map(\.rawValue))
            case .observe: return choices(["observe"])
            case .steps:
                let variants = (scope == .position ? positionSteps : desktopSteps).filter { variant in
                    !redirect || !variant.actions.contains { $0 == .delay || $0 == .wait || $0 == .watch }
                }
                return array(["anyOf": variants.compactMap { $0.definition(scope, direct: direct) }], 1, scope == .position ? 1 : 12)
            case .waitFor: return choices(direct || scope == .position || scope == .inspect ? ["screen"] : ["screen", "user", "step"])
            case .lines: return integer(1, 60)
            case .seconds: return integer(1, 600)
            case .delay: return integer(0, 3000)
            case .duration: return integer(30, 10000)
            case .button: return choices(["single", "secondary"])
            case .modifiers: return array(choices(Chord.Modifier.allCases.map(\.rawValue)), 1, 4)
            case .point: return array(integer(0, 1000), 2, 2)
            case .rect: return array(integer(0, 1000), 4, 4)
            case .pages: return array(integer(1, 10000), 1, PageHistory.comparisonWidth)
            case .markChange:
                return ["anyOf": [
                    PlannerTools.object(["center": Parameter.point.schema(scope)]),
                    PlannerTools.object(["edit": choices(["whole","append","insert","replace","remove"]),
                                         "caption": Parameter.caption.schema(scope), "line": Parameter.nullable(.line).schema(scope)]),
                    PlannerTools.object(["ink": Parameter.nullable(.ink).schema(scope),
                                         "size": Parameter.nullable(.size).schema(scope),
                                         "background": Parameter.nullable(.plate).schema(scope)])
                ]]
            case .pins:
                let style: Map = ["ink": Parameter.ink.schema(scope), "size": Parameter.size.schema(scope),
                                  "background": Parameter.plate.schema(scope), "life": Parameter.life.schema(scope)]
                let point = Parameter.point.schema(scope)
                func pin(_ shapes: [String], styled: Bool = true, extra: Map = [:]) -> Map {
                    var fields: Map = styled ? style : [:]
                    fields["id"] = Parameter.nonempty(60).schema(scope)
                    fields["rect"] = Parameter.rect.schema(scope)
                    fields["text"] = Parameter.caption.schema(scope)
                    fields["shape"] = choices(shapes)
                    fields.merge(extra) { _, value in value }
                    return PlannerTools.object(fields)
                }
                return array(["anyOf": [
                    pin(["ring", "box", "label"], styled: false), pin(["ring", "box", "label"]),
                    pin(["pointer"], extra: ["origin": point]),
                    pin(["line"], extra: ["path": array(point, 2, 100)]),
                    pin(["label"], extra: ["parent": Parameter.nonempty(60).schema(scope)])
                ]], 1, 24)
            case .ink: return choices(InkColor.wireNames)
            case .plate:
                var colors = choices(InkColor.backgroundNames)
                colors["description"] = "文字底色。none 为透明，auto 跟随笔色。"
                return colors
            case .size: return ["type": "integer", "enum": LetterSize.wirePoints,
                                "description": LetterSize.wireDescription]
            case .life: return choices(["brief", "reading", "pinned"])
            case .nullable(let parameter): return ["anyOf": [parameter.schema(scope), ["type": "null"] as Map]]
            }
        }
    }
}
