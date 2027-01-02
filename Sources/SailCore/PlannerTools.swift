import Foundation

/// Only full visual turns advertise this catalog. Narrow position, typing,
/// background and intent requests keep their own decoders.
enum PlannerTools {
    typealias Map = [String:Any]
    static func isAside(_ name: String) -> Bool {
        PlannerCapabilities.functionByName[name]?.action.isAside == true
    }

    static let wheelGuide = "向下看后文用 scroll_down，向上看前文用 scroll_up。lines 为正行数，at 落在目标区域内可见的正文上，避开标题、空白和边缘。"

    private static func operatingGuide(history: Bool, marks: Bool, workspace: WorkspaceTools, openingOnly: Bool, direct: Bool, redirect: Bool) -> String {
        var sections = [
            "只调用函数。核对 goal、补充与回执，继续未完成部分。" +
                (redirect ? "本轮已观察过。依据当前画面判断完成、换方法或说明具体阻碍，勿重复等待或操作。" : "加载中用 wait，不重发。") +
                (direct ? "确实无法推进用 reply 的 blocked 说明具体条件，勿用答复代替操作。" : "目标不明用 ask。"),
            direct ? (openingOnly ? "只给确定的第一个动作。act 的 steps 仅一项，先写 op。" :
                "act 只写 steps，每步先写 op。仅同一窗口内可确定的动作才能连续给出。聚焦与明确的原文可同组，仅用户明确要求提交时追加 return。遇页面、候选项或目标变化，先停下观察。") :
            openingOnly ? "只给确定的第一个动作。act 先写 after=observe、sequence=false，再写 steps，只有一项，先写 op。"
                : "同一窗口内可确定的连续操作用一次 act。先写 after=observe、sequence（单步 false，2–12 步 true），再写 steps，每步先写 op。聚焦快捷键 hotkey 和已明确的原文 type_text 可放同组。仅用户明确要求提交时追加 return。新页面、候选列表或目标需核实时结束本组，观察后继续。memo、title 不变时留空。",
            "单个目标用 point_out，多个或并列用 draw。rect 为整屏左、上、宽、高，宽高为正，左+宽、上+高均不超过 1000。保留此前指定的对象和比较标准，估计需说明依据。简答用 reply，尚有后续填 finished=false。全部完成才用 done。"
        ]
        sections.append(wheelGuide)
        if !openingOnly { sections.append("可附加 task 命名或 take_note 记下跨页事实，不触发操作。") }
        if marks { sections.append("修改现有标注只用 marks 中的编号。") }
        if history { sections.append("确需回看用 look_back，定位仍以当前整屏为准。") }
        if !workspace.isEmpty {
            sections.append("只需一步时优先使用对应的窗口工具。若聚焦后可在同一窗口直接输入，合并到 act。网站或应用内的操作保留原范围。窗口工具独立使用，等新画面后再做下一步。")
        }
        return "\n" + sections.joined(separator: "\n")
    }

    enum Scope: String, CaseIterable, Sendable {
        case screen, history, inspect, position, review, tidy
    }

    static let reviewTools = Set(PlannerCapabilities.offered(.review, marks: true).map(\.name))
    static let tidyTools = Set(PlannerCapabilities.offered(.tidy, marks: true).map(\.name))
    static let positionTools = Set(PlannerCapabilities.offered(.position, marks: false).map(\.name))
    static let inspectionTools = Set(PlannerCapabilities.offered(.inspect, marks: false).map(\.name))

    /// Names alone cannot distinguish the original and steps-only
    /// signatures. Both transports pin the decoder to the outgoing schema.
    enum ActFormat: Sendable, Equatable {
        case original, steps, opening

        init(_ definitions:[Map]) {
            guard let action = definitions.first(where:{ $0["name"] as? String == "act" }),
                  let parameters = action["parameters"] as? Map,
                  let fields = parameters["properties"] as? Map, fields.count == 1,
                  parameters["required"] as? [String] == ["steps"],
                  let steps = fields["steps"] as? Map, steps["type"] as? String == "array"
            else { self = .original; return }
            self = steps["maxItems"] as? Int == 1 ? .opening : .steps
        }
    }

    /// Both transports recover this policy from the tools actually offered.
    /// A review without editable marks has only the terminal "done" tool.
    enum CallMode: Sendable {
        case single, visual, review

        init(_ names: Set<String>) {
            if names.contains("act") && names.contains("draw") {
                self = .visual
            } else if names == reviewTools || names == tidyTools || names == ["done"] {
                self = .review
            } else {
                self = .single
            }
        }
    }

    /// A variant owns its descriptions, offered names and billing size.
    /// Cache keys contain capability bits only, never labels or window IDs.
    enum Route: Hashable {
        case quick(erase: Bool, restore: Bool)
        case visual(Scope, marks: Bool, workspace: WorkspaceTools = [], openingOnly: Bool = false, direct: Bool = false, redirect: Bool = false)

        @MainActor private static var menus: [Route: Menu] = [:]

        @MainActor func menu() throws -> Menu {
            if let ready = Self.menus[self] { return ready }
            let menu = try Menu(self)
            Self.menus[self] = menu
            return menu
        }
    }

    struct Menu {
        let definitions: [Map]
        let names: Set<String>
        let actFormat: ActFormat
        let ordered: Data?
        let guide: String
        let parallel: Bool
        let byteCount: Int

        fileprivate init(_ route: Route) throws {
            switch route {
            case .quick(let erase, let restore):
                definitions = quickTools(erase: erase, restore: restore)
                guide = EntryRoute.guide(hasOverlays: erase || restore)
            case .visual(let scope, let marks, let workspace, let openingOnly, let direct, let redirect):
                definitions = PlannerCapabilities.definitions(scope, marks: marks, workspace: workspace, openingOnly: openingOnly, direct: direct, redirect: redirect)
                switch scope {
                case .screen, .history:
                    guide = operatingGuide(history: scope == .history, marks: marks, workspace: workspace, openingOnly: openingOnly, direct: direct, redirect: redirect)
                case .review, .tidy:
                    guide = "\n只用当前标注工具。每次指定一个已有编号，每个标注只改一次。无需修改用 done。"
                case .position:
                    guide = "\n用 act，after 为 observe，steps 仅一项。单击用 click，确需双击用 double_click，传入 at。" + wheelGuide +
                        "看不清用 look_closer，未加载用 wait。rect 宽高为正，左+宽、上+高均不超过 1000。" +
                        (direct ? "结合目标和当前画面自行定位，不发起确认。" : "有歧义用 ask。")
                case .inspect:
                    guide = "\n只调用一次观察工具。优先用 point_out 或 draw 指出结果，不输出操作。rect 宽高为正，左+宽、上+高均不超过 1000。"
                }
            }
            names = Set(definitions.compactMap { $0["name"] as? String })
            actFormat = ActFormat(definitions)
            parallel = CallMode(names) != .single
            ordered = try PlannerEncoding.orderedSchema(definitions)
            byteCount = (ordered?.count ?? 2) + guide.utf8.count
        }
    }

    // Both routes use the same strict schema and parameter ordering.
    static func object(_ fields: Map) -> Map {
        ["type": "object", "properties": fields, "required": PlannerEncoding.order(fields),
         "additionalProperties": false]
    }

    static func tool(_ name: String, _ purpose: String, _ fields: Map) -> Map {
        ["type": "function", "name": name, "description": purpose, "strict": true,
         "parameters": object(fields)]
    }

    static var quick: [Map] { quickTools(erase:false,restore:false) }
    static func quickTools(erase:Bool,restore:Bool) -> [Map] {
        EntryRoute.definitions(canHide: erase, canRestore: restore)
    }
    static func quickResult(_ name: String, arguments: String) throws -> String {
        guard arguments.utf8.count <= 1800 else { throw ProposalError("快速工具参数过长。") }
        let result = try EntryRoute.decode(name, ToolAssembly.object(arguments))
        return String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
    }

    static func catalog(history: Bool, marks: Bool = false, position: Bool = false, inspecting: Bool = false) -> [Map] {
        let scope: Scope = position ? .position : inspecting ? .inspect : history ? .history : .screen
        return PlannerCapabilities.definitions(scope, marks: marks)
    }

    /// Native calls have no generic op field. Produce one typed step and
    /// let the ordinary decoder validate its values and contextual rules.
    struct Normalized {
        let step: Map
        let after: Proposal.Outcome
    }

    static func normalize(_ function: PlannerCapabilities.Function, _ input: Map) throws -> Normalized {
        var row = input
        var action = function.action
        var observe = action.workspace != nil || action == .detail || action == .history || action == .ask
        let expected = Set(function.parameters.keys)
        // The compatibility exceptions below are closed signatures, never
        // arbitrary extra fields. Legacy wait, done and reply predate strict tools.
        switch action {
        case .adjustMark:
            guard Set(row.keys) == expected, let change = row["change"] as? Map else {
                throw ProposalError("请给出一个标注编号和一项修改。")
            }
            let id = try Fields(row).identifier()
            let keys = Set(change.keys)
            if keys == ["center"], let center = change["center"] {
                action = .moveMark
                row = ["id": id, "at": center]
            } else if keys == ["caption", "line"] || keys == ["caption", "line", "edit"], let text = change["caption"] {
                action = .editCaption
                row = ["id": id, "text": text]
                row["edit"] = change["edit"]
                if !(change["line"] is NSNull) { row["line"] = change["line"] }
            } else if keys == ["ink", "size", "background"] {
                action = .style
                row = change.filter { !($0.value is NSNull) }
                guard !row.isEmpty else { throw ProposalError("没有需要修改的外观属性。") }
                row["id"] = id
            } else { throw ProposalError("标注修改一次只能指定一种操作。") }
        case .batch, .nameTask, .takeNote: throw ProposalError("该工具不能作为独立步骤。")
        case .wait:
            observe = true
            if Set(row.keys) == ["seconds"] { action = .watch }
            else {
                guard Set(row.keys) == expected else { throw ProposalError("等待参数无效。") }
                switch row["for"] as? String {
                case "screen": row = ["seconds": 2]; action = .watch
                case "user": row = [:]; action = .waitForUser
                case "step": row = [:]; action = .waitForStep
                default: throw ProposalError("等待类型应为 screen、user 或 step。")
                }
            }
        case .finding:
            guard row["text"] != nil, Set(row.keys).isSubset(of: expected) else { throw ProposalError("回答参数无效。") }
            observe = try Fields(row).boolean("finished") == false
            row.removeValue(forKey: "finished")
            if let value = row.removeValue(forKey:"outcome") {
                guard let name = value as? String, let kind = ReplyOutcome(rawValue:name),
                      !observe || kind == .answer else { throw ProposalError("回答结果无效。") }
            }
            for key in expected where key != "text" && row[key] is NSNull { row.removeValue(forKey: key) }
            guard row.count == 1 || row["at"] != nil else { throw ProposalError("指定回答样式时请给出位置。") }
            row["outcome"] = input["outcome"]
        case .finish:
            guard row.isEmpty || Set(row.keys) == ["text"] else { throw ProposalError("完成参数无效。") }
            if row.isEmpty { row["text"] = "已完成" }
            action = .answer
        default:
            guard Set(row.keys) == expected else {
                throw ProposalError("\(function.name) 仅接受这些参数：\(expected.sorted().joined(separator: " "))。")
            }
        }
        guard let operation = PlannerCapabilities.canonical[action] else { throw ProposalError("未提供该工具。") }
        row["op"] = operation
        return Normalized(step: row, after: observe ? .observe : .complete)
    }

    static func plan(_ name: String, arguments: String) throws -> String {
        guard let function = PlannerCapabilities.functionByName[name] else { throw ProposalError("未提供该工具。") }
        let args = try ToolAssembly.object(arguments)
        if function.action == .batch { return arguments }
        let normalized = try normalize(function, args)
        return try ToolAssembly.json(["after": normalized.after.rawValue, "steps": [normalized.step]])
    }

    static func compose(_ calls:[ModelReply.Call], streamed:Bool) throws -> (String,[Int]) {
        let value = try ToolAssembly.finish(calls)
        return (value.body,value.widths)
    }
}

/// One ordered function-call transcript. UI annotations can be independent, but
/// every keyboard/mouse row after a failed input or a wait depends on a new view.
/// Metadata can follow that barrier without becoming an input. Widths count only
/// instructions actually adopted, so receipts are attributable to the right call.
struct ToolAssembly {
    typealias Map = PlannerTools.Map
    typealias Call = ModelReply.Call
    private var steps = [Map]()
    private var widths = [Int]()
    private var issues = [String:String]()
    private var singleContent = false
    private var title:String?
    private var clearsTitle = false
    private var notes = [String]()
    private var after = "observe"
    private var closed = false
    private var actions = false
    private var hasInk = false
    private var needsObservation = false
    private var restrictedScope: PlannerTools.Scope?
    private var offered: Set<String>?
    private var actFormat = PlannerTools.ActFormat.original

    static func json(_ value:Map) throws -> String {
        String(decoding:try JSONSerialization.data(withJSONObject:value,options:.sortedKeys),as:UTF8.self)
    }
    static func object(_ arguments:String) throws -> Map {
        let data = Data(arguments.utf8)
        guard data.count <= 100_000 else { throw ProposalError("工具参数过长。") }
        try PlanSyntax.check(data)
        guard let row = try? JSONSerialization.jsonObject(with:data) as? Map else {
            throw ProposalError("工具参数不完整。")
        }
        return row
    }
    static func finish(_ calls: [Call], reviewing: Bool = false, scope: PlannerTools.Scope? = nil,
                       offered: Set<String>? = nil, actFormat:PlannerTools.ActFormat = .original) throws
        -> (body: String, widths: [Int], issues: [String: String]) {
        guard (1...12).contains(calls.count), calls.allSatisfy({ (1...256).contains($0.id.utf8.count) }),
              Set(calls.map(\.id)).count == calls.count else {
            throw ProposalError("工具数量或编号无效。")
        }
        var draft = Self()
        draft.restrictedScope = scope
        draft.offered = offered
        draft.actFormat = actFormat
        let content = calls.filter { !PlannerTools.isAside($0.name) }
        if actFormat == .opening, content.contains(where:{ $0.name == "act" }),
           content.count != 1 { throw ProposalError("首步只能选择一个操作。") }
        // A redundant done must neither close the batch before its marks nor
        // turn a failed drawing into success. Preserve one receipt per call.
        let marksOnly = content.contains { $0.name == "point_out" || $0.name == "draw" }
            && content.allSatisfy { ["point_out","draw","done"].contains($0.name) }
        draft.singleContent = content.filter { !marksOnly || $0.name != "done" }.count == 1
        for call in calls {
            if marksOnly && call.name == "done" { draft.widths.append(0) }
            else { draft.accept(call) }
        }
        if reviewing, calls.count > 1 {
            // A review is applied atomically. Each call must address one
            // distinct mark, even when the service returns unique call IDs.
            let targets = Set(draft.steps.compactMap { $0["id"] as? String })
            guard targets.count == calls.count else {
                throw ProposalError("批量复查需要为每个标注提供一个不同的有效编号。")
            }
        }
        if marksOnly && draft.steps.isEmpty {
            throw ProposalError.invalidMark
        }
        if marksOnly && content.contains(where:{ draft.issues[$0.id] != nil }) {
            // Keep any valid marks. Return per-call results on a fresh view.
            draft.after = "observe"
        }
        // A trailing delay has no dependant left. Drop it, not a valid click.
        while draft.steps.last?["op"] as? String == "delay", let index = draft.widths.lastIndex(where:{ $0 > 0 }) {
            draft.widths[index] -= 1
            draft.steps.removeLast()
        }
        if draft.steps.isEmpty {
            // A title or note can stand alone. It must not conceal a failed
            // action and turn a rejected plan into a successful empty turn.
            let rejected = content.filter { draft.issues[$0.id] != nil }
            let hasNote = draft.title != nil || draft.clearsTitle || !draft.notes.isEmpty
            guard rejected.isEmpty, hasNote else {
                let known = PlannerCapabilities.functionByName
                let failures = (rejected.isEmpty ? calls : rejected).prefix(4).map { call -> String in
                    // Return the safe tool name and shape, never echo arguments.
                    let name = known[call.name] != nil ? call.name : "unknown"
                    let issue = draft.issues[call.id] ?? "invalid_arguments"
                    return "\(name) (\(issue))"
                }
                throw ProposalError("没有可采用的工具。\(failures.joined(separator:"、"))。按当前工具定义重新给出参数，保留已生效的操作。")
            }
        }
        var root:Map = ["after":draft.after, "steps":draft.steps, "sequence":draft.actions && draft.steps.count > 1]
        if draft.steps.isEmpty { root["steps"] = [["op":"record_context"]] }
        if let title = draft.title { root["title"] = title }
        if draft.clearsTitle { root["title"] = NSNull() }
        if !draft.notes.isEmpty { root["memo"] = draft.notes.joined(separator:"\n") }
        let body = try json(root)
        _ = try PlanDecoder.decode(body, privateWords:nil, workspace:.all)
        return (body,draft.widths,draft.issues)
    }

    private mutating func aside(_ name:String, _ row:Map) throws {
        // Check aliases inside act as well as standalone calls. A malformed
        // note cannot invalidate or replay a step already sent to the UI.
        guard offered?.contains(name) != false else { throw ProposalError("本轮未提供记事工具。") }
        let naming = name == "task"
        let key = naming ? "name" : "text"
        guard row.count == 1, let value = row[key] else { throw ProposalError("记事参数无效。") }
        if naming, value is NSNull { title = nil; clearsTitle = true; return }
        guard let text = (value as? String)?.trimmed, !text.isEmpty, text.count <= (naming ? 42 : 600),
              !ConversationHistory.isSensitive(text), !Boundary.sensitive(text)
        else { throw ProposalError("任务名或笔记无效。") }
        if naming { title = text; clearsTitle = false }
        else if !notes.contains(text) {
            guard (notes + [text]).joined(separator:"\n").count <= 600 else { throw ProposalError("笔记过长。") }
            notes.append(text)
        }
    }

    private mutating func accept(_ call:Call) {
        let start = steps.count
        defer { widths.append(steps.count - start) }
        let function = PlannerCapabilities.functionByName[call.name]
        do {
            guard let function else { throw ProposalError("未提供该工具。") }
            let action = function.action
            if action.isAside {
                try aside(call.name, Self.object(call.arguments))
                return
            }
            if action == .batch {
                try acceptAct(call)
                return
            }
            guard !closed, steps.count < 12 else { return }
            if actions && action != .wait { closed = true; return }
            let normalized = try PlannerTools.normalize(function, Self.object(call.arguments))
            var step = normalized.step
            if action == .wait, restrictedScope == .inspect || restrictedScope == .position,
               step["op"] as? String != "watch" {
                throw ProposalError("本轮只能等待画面更新。")
            }
            if action == .locate {
                _ = try PlanDecoder.decodeObject(Fields(["after": normalized.after.rawValue, "steps": [step]] as Map))
                // Keep the single-target pin for the in-place answer. If another
                // call follows, treat it as one of several independent marks.
                if singleContent && steps.isEmpty {
                    steps.append(step)
                    after = "complete"
                    closed = true
                    return
                }
                guard let rect = step["rect"], let text = step["text"] else { throw ProposalError("缺少标注位置或文字。") }
                step = ["op":"mark","track":false,"pins":[["shape":"ring","id":"finding-\(steps.count+1)",
                    "rect":rect,"text":text] as Map]]
            }
            let drawing = action.isDrawing
            let observe = action.needsMarkReview
            let next = drawing ? ((needsObservation || observe) ? "observe":"complete") : normalized.after.rawValue
            try adopt(step,outcome:next,series:actions)
            hasInk = hasInk || drawing
            needsObservation = needsObservation || observe
            if !drawing { closed = true }
        } catch {
            issues[call.id] = "invalid_arguments"
            if function?.action.isDrawing != true && function?.action.isAside != true { closed = true }
        }
    }

    private mutating func acceptAct(_ call:Call) throws {
        let plan = try Self.object(call.arguments)
        let header = try Fields(plan)
        try header.onlyPlanHeader()
        let compact = plan.count == 1 && plan["steps"] != nil && actFormat != .original
        if actFormat != .original, !compact { throw ProposalError("首步参数包含未提供的字段。") }
        guard try compact || header.string("after") == "observe", let rows = plan["steps"] as? [Any],
              (1...12).contains(rows.count), actFormat != .opening || rows.count == 1
        else { throw ProposalError("动作行无效。") }
        let sequence = try header.boolean("sequence") ?? false
        if restrictedScope == .position {
            guard rows.count == 1, !sequence, let row = rows.first as? Map, let name = row["op"] as? String,
                  let action = PlannerCapabilities.byName[name]?.action,
                  PlannerCapabilities.positionSteps.contains(where: { $0.actions.contains(action) })
                    || action == .tap || action == .select else {
                throw ProposalError("仅允许单个定位动作。")
            }
        }
        for value in rows {
            guard var row = value as? Map, let op = row["op"] as? String else {
                issues[call.id] = "invalid_step"
                closed = true
                continue
            }
            if PlannerTools.isAside(op) {
                row.removeValue(forKey:"op")
                do { try aside(op,row) } catch { issues[call.id] = "invalid_note" }
                continue
            }
            if hasInk { after = "observe"; closed = true }
            guard !closed, steps.count < 12 else {
                if issues[call.id] == nil { issues[call.id] = "needs_observation" }
                continue
            }
            do {
                guard op != PlannerCapabilities.signedWheel.name else {
                    throw ProposalError("请指定滚动方向和位置。")
                }
                guard WorkspaceTools.operations[op] == nil else {
                    throw ProposalError("窗口工具必须单独调用。")
                }
                if PlannerCapabilities.byName[op]?.action == .history,
                   offered?.contains("look_back") == false {
                    throw ProposalError("本轮未提供可回看的画面。")
                }
                if op == "wait" {
                    row.removeValue(forKey:"op")
                    guard let function = PlannerCapabilities.functionByAction[.wait] else { throw ProposalError("无效等待。") }
                    let wait = try PlannerTools.normalize(function, row)
                    try adopt(wait.step, outcome: "observe", series: actions)
                    closed = true
                } else {
                    try adopt(row,outcome:"observe",series:true)
                    actions = true
                    if !Self.chainOps.contains(op) { closed = true }
                }
            } catch {
                issues[call.id] = "invalid_step"
                closed = true
            }
        }
        for (key,name,field) in [("title","task","name"),("memo","take_note","text")] {
            guard let text = plan[key], (text as? String)?.trimmed.isEmpty != true else { continue }
            do { try aside(name,[field:text]) } catch { issues[call.id] = "invalid_note" }
        }
    }

    static let chainOps = PlannerCapabilities.chainOps

    private mutating func adopt(_ row:Map, outcome:String, series:Bool) throws {
        let candidate = steps + [row]
        if series && row["op"] as? String == "delay" {
            guard !steps.isEmpty, candidate.count < 12 else { throw ProposalError("暂停应位于两个动作之间。") }
            let step = try PlanDecoder.decodeStep(row)
            guard case .direct(let item) = step, case .pause(let ms) = item.action, (0...3000).contains(ms)
            else { throw ProposalError("无效暂停。") }
        } else {
            let plan:Map = ["after":outcome,"steps":candidate,"sequence":series && candidate.count > 1]
            _ = try PlanDecoder.decodeObject(Fields(plan), workspace: .all)
        }
        steps = candidate
        after = outcome
    }
}
