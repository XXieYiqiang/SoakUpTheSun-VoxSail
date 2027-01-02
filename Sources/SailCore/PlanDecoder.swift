import CoreFoundation
import Foundation

/// Decoder for the model's small declarative vocabulary. There is no generic function call,
/// URL, file path, process identifier or "approved" flag. The streaming path uses the same schema
/// for each independently completed step and checks the whole reply again.
public enum PlanDecoder {
    static let fixedClicks: [String: Press] = PlannerCapabilities.byName.compactMapValues { operation in
        if case .click(let kind) = operation.action { return kind }
        return nil
    }
    static let fixedFields = PlannerCapabilities.byName.compactMapValues {
        $0.form == .fixed ? $0.required : nil
    }

    public static func decode(_ response: String) throws -> Proposal {
        try decode(response, privateWords:nil)
    }

    static func decode(_ response: String, privateWords: [WordBox]?, workspace: WorkspaceTools = []) throws -> Proposal {
        do { return try decodePlan(response, privateWords:privateWords, workspace:workspace) } catch let error as ProposalError { throw error } catch let error
            as SailError
        { throw ProposalError(error.message) } catch is CancellationError { throw CancellationError() } catch {
            throw ProposalError("方案须为一个完整的 JSON 对象。")
        }
    }

    private static func decodePlan(_ response: String, privateWords: [WordBox]?, workspace: WorkspaceTools) throws -> Proposal {
        guard response.utf8.count <= 100_000 else { throw ProposalError("方案过长。") }
        let data = Data(response.utf8)
        try PlanSyntax.check(data)
        return try decodeObject(Fields(JSONSerialization.jsonObject(with: data)), privateWords: privateWords,
                                workspace: workspace)
    }

    static func decodeStep(_ row: [String: Any]) throws -> Instruction {
        let root: [String: Any] = ["after": "observe", "steps": [row]]
        do {
            let proposal = try decodeObject(Fields(root))
            guard proposal.instructions.count == 1, let item = proposal.instructions.first else {
                throw ProposalError("每条动作消息只能包含一个操作。")
            }
            return item
        } catch let error as SailError { throw ProposalError(error.message) }
    }

    /// The caller has already checked the source bytes for duplicate keys.
    /// Tool assembly and streaming use this same validation without repeatedly
    /// serializing and reparsing a growing array of steps.
    static func decodeObject(_ root: Fields, privateWords: [WordBox]? = nil, workspace: WorkspaceTools = []) throws -> Proposal {
        try root.onlyPlanHeader()
        let sequence = try root.boolean("sequence") ?? false
        guard var after = Proposal.Outcome(rawValue: try root.string("after")),
            let list = root.raw["steps"] as? [Any], (1...12).contains(list.count)
        else {
            throw ProposalError("请给出 after 和 1 到 12 个步骤。")
        }
        let title = root.raw["title"] is NSNull ? nil : try root.optional("title", max: 70)
        let clearsTitle = root.raw["title"] is NSNull
        let memo = try root.optional("memo", max: 600)
        var actions = [Instruction]()
        var painted = false
        for (n, value) in list.enumerated() {
            var row = try Fields(value)
            let name = try row.string("op", max: 20)
            guard let operation = PlannerCapabilities.byName[name] else { throw ProposalError("存在未支持的操作。") }
            let intent = operation.action
            if intent == .recordContext {
                guard list.count == 1, row.raw.count == 1, !sequence, after == .observe,
                      clearsTitle || title?.trimmed.isEmpty == false || memo?.trimmed.isEmpty == false else {
                    throw ProposalError("记事只能记录上下文并继续观察。")
                }
                return Proposal([], after: .observe, title: title, memo: memo, clearsTitle: clearsTitle)
            }
            if intent.workspace != nil {
                guard after == .observe, !sequence, list.count == 1 else {
                    throw ProposalError("窗口工具每次只能执行一项，执行后需要重新观察。")
                }
                actions.append(try workspace.instruction(name, fields: row))
                continue
            }
            var label: WordBox?
            // Private visual plans sometimes declare a click complete before
            // it happens. Only strengthen the postcondition for a lone click.
            // Never drop an unverified label or weaken the ordinary schema.
            if let privateWords, !sequence, list.count == 1,
               intent == .tap || intent == .select || fixedClicks[name] != nil {
                if after == .complete { after = .observe }
                if intent == .tap, row.raw["text"] != nil {
                    let name = try row.string("text", max:140)
                    let point = try row.point("at")
                    guard let hit = try? WordLocator.locate(name, in:privateWords, partial:false),
                          hit.area.contains(point) else {
                        throw ProposalError("点按文字和坐标没有唯一匹配。请重新核对画面，tap 只用 at，select 只用 text。")
                    }
                    label = hit
                    var fields = row.raw
                    fields.removeValue(forKey:"text")
                    row = try Fields(fields)
                }
            }
            try operation.validate(row)
            let afterMarks = n == list.count - 1 && actions.allSatisfy { instruction in
                guard case .direct(let item) = instruction else { return false }
                switch item.action {
                case .paint,.erase,.revise: return true
                default: return false
                }
            }
            if intent == .waitForUser || intent == .waitForStep {
                guard after == .observe, afterMarks || (sequence && n == list.count - 1) else {
                    throw ProposalError("等待用户应放在最后一步。")
                }
                var item = PlanItem(intent == .waitForUser ? .ask("等你补充。") : .handoff("等你完成这一步。"))
                item.passiveWait = true
                actions.append(.direct(item))
                continue
            }
            if intent == .finding {
                if row.raw["at"] == nil { try row.only("op text outcome") }
                guard !sequence, after != .guide, afterMarks else { throw ProposalError("答案只可跟在标注后面。") }
                var result = PlanItem(.answer(try row.string("text", max: 140)))
                result.replyOutcome = try row.choice("outcome")
                if let kind = result.replyOutcome, kind != .answer, after != .complete {
                    throw ProposalError("终态答复必须结束本轮。")
                }
                if row.raw["at"] != nil, case .answer(let text) = result.action {
                    let point = try row.point("at")
                    var pin = Pin(area:Patch(around:point,width:0.025,height:0.035),caption:text,
                                  style:.label,ink:try row.choice("ink") ?? .blue,id:"answer")
                    pin.lifetime = try row.choice("life") ?? .reading
                    pin.lettering = try row.lettering() ?? .normal
                    try row.applyBackground(to:&pin)
                    try Boundary().validate(.paint([pin],replace:false,follow:false))
                    result.replyPin = pin
                }
                result.isFinding = true
                actions.append(.direct(result))
                continue
            }
            if intent == .locate {
                guard !sequence, after == .complete, list.count == 1 else {
                    throw ProposalError("定位结果必须单独返回，不能与输入操作混用。")
                }
                let caption = try row.string("text", max: 140)
                var pin = Pin(area:try row.rect(),caption:caption,style:.ring,id:"finding")
                pin.lifetime = .reading
                try Boundary().validate(.paint([pin],replace:false,follow:false))
                var result = PlanItem(.answer(caption))
                result.replyPin = pin
                actions.append(.direct(result))
                continue
            }
            if intent == .select {
                guard let kind = Press(rawValue: try row.optional("kind") ?? "single"),
                    after == .observe && (sequence || n == list.count - 1)
                else { throw ProposalError("文字定位的点按需要观察后续画面。") }
                actions.append(.locate(try row.string("text", max: 140), .click(kind, [])))
                continue
            }
            let action = try parse(operation.action, row)
            try Boundary().validate(action)
            var item = PlanItem(
                action, reason: try row.optional("why", max: 180) ?? "",
                needsPermission: try row.boolean("review") ?? false)
            if let label {
                item.needsPermission = item.needsPermission || label.requiresReview
                item.target = label.text
            }
            if case .answer(let text) = action, row.raw["at"] != nil {
                let center = try row.point("at")
                var pin = Pin(
                    area: Patch(around: center, width: 0.025, height: 0.035), caption: String(text.prefix(500)),
                    style: .label, ink: try row.choice("ink") ?? .blue,
                    id: row.raw["id"] == nil ? "answer" : try row.identifier())
                pin.lifetime = try row.choice("life") ?? .reading
                pin.lettering = try row.lettering() ?? .normal
                try row.applyBackground(to:&pin)
                item.replyPin = pin
                painted = true
            }
            if case .paint = action { painted = true }
            if !sequence && action.endsRound && (n != list.count - 1 || after != .observe) {
                throw ProposalError("一次只安排一个输入、提问或新画面请求，放在最后，after 设为 observe。")
            }
            if case .answer = action, n != list.count - 1 || after == .observe {
                throw ProposalError("回答必须放在最后，并明确结束或等待教学操作。")
            }
            actions.append(.direct(item))
        }
        guard after != .guide || painted else { throw ProposalError("等待用户操作时，须标出目标。") }
        let proposal = Proposal(actions, after: after, title: title, memo: memo, sequence: sequence, clearsTitle:clearsTitle)
        if sequence { try proposal.checkSequence() }
        return proposal
    }

    private static func parse(_ action: PlannerAction, _ f: Fields) throws -> SailAction {
        // Mutually exclusive signatures have already passed the base shape.
        func keys(_ fields: String) throws { try f.only("op why review " + fields) }
        switch action {
        case .click(let button): return .click(try f.point("at"), button)
        case .launch:
            return .launch(try f.string("app", max: 70))
        case .tap:
            let p = try f.point("at")
            guard let how = Press(rawValue: try f.optional("kind") ?? "single") else {
                throw ProposalError("点按类型无法识别。")
            }
            if let modifiers = f.raw["modifiers"] {
                guard let names = modifiers as? [String], how == .single, (1...4).contains(names.count) else {
                    throw ProposalError("修饰键只能用于单击。")
                }
                let mods = names.compactMap(Chord.Modifier.init)
                guard mods.count == names.count else { throw ProposalError("修饰键名称无效。") }
                return .modifiedClick(p, mods)
            }
            return .click(p, how)
        case .hover:
            return .hover(try f.point("at"))
        case .drag:
            return .drag(try f.point("at"), try f.point("end"))
        case .scroll(.signed):
            return .scroll(try f.number("lines"), f.raw["at"] == nil ? nil : try f.point("at"))
        case .scroll(let direction):
            let lines = try f.number("lines")
            guard lines > 0 else { throw ProposalError("滚动行数必须为正整数。") }
            return .scroll(direction == .down ? -lines : lines, try f.point("at"))
        case .type:
            return .text(try f.string("text", max: 12000, allowWhitespace: true))
        case .shortcut:
            return .key(try Chord(f.string("chord", max: 90)))
        case .release:
            return .releasePressed
        case .hold, .sustain:
            let input: HeldInput
            if f.raw["chord"] != nil {
                try keys(action == .hold ? "chord ms" : "chord")
                let key = try f.string("chord", max: 90)
                if let m = Chord.Modifier(rawValue: key) {
                    input = .modifier(m)
                } else {
                    input = .combo(try Chord(key))
                }
            } else {
                try keys(action == .hold ? "at ms kind" : "at kind")
                guard let kind = Press(rawValue: try f.optional("kind") ?? "single") else {
                    throw ProposalError("长按类型无效。")
                }
                input = .button(kind, try f.point("at"))
            }
            if action == .sustain { return .sustain(input) }
            return .hold(input, try f.number("ms"))
        case .delay:
            return .pause(try f.number("ms"))
        case .watch:
            return .awaitChange(try f.number("seconds"))
        case .draw:
            guard let items = f.raw["pins"] as? [Any], (1...24).contains(items.count) else {
                throw ProposalError("每组标注要有 1 到 24 个目标。")
            }
            let pins = try items.map { try readPin(Fields($0)) }
            let roots = Set(pins.filter({ $0.attachedTo == nil }).map(\.id))
            guard pins.allSatisfy({ $0.attachedTo.map(roots.contains) ?? true }) else {
                throw ProposalError("标签只能关联同组的独立标注。")
            }
            return .paint(pins, replace: try f.boolean("replace") ?? false, follow: try f.boolean("track") ?? true)
        case .editCaption:
            let line = f.raw["line"] == nil ? nil : try f.number("line")
            guard (1...500).contains(line ?? 1) else { throw ProposalError("标注行号无效。") }
            let id = try f.identifier(), value = try f.string("text", max: 500, allowWhitespace: true)
            guard let edit = try f.optional("edit") else { return .revise(.caption(id: id, line: line, value: value)) }
            let patch: CaptionPatch
            switch (edit, line) {
            case ("whole", nil): patch = .whole(value)
            case ("append", nil) where !value.trimmed.isEmpty: patch = .append(value)
            case ("replace", let n?) where !value.trimmed.isEmpty: patch = .replace(line: n, value)
            case ("insert", let n?) where !value.trimmed.isEmpty: patch = .insert(before: n, value)
            case ("remove", let n?) where value.isEmpty: patch = .remove(line: n)
            default: throw ProposalError("请核对标注的编辑方式、行号和内容。")
            }
            return .revise(.edit(id: id, patch: patch))
        case .moveMark:
            return .revise(.relocate(id: try f.identifier(), center: try f.point("at")))
        case .style:
            let ink: InkColor? = try f.choice("ink")
            let size = try f.lettering()
            let (background,plate) = try f.backplate()
            guard ink != nil || size != nil || background != nil else { throw ProposalError("没有给出标注样式。") }
            return .revise(
                .style(
                    id: f.raw["id"] == nil ? nil : try f.identifier(), color: ink, size: size, background: background,plate:plate))
        case .erase:
            return .erase(f.raw["id"] == nil ? nil : try f.identifier())
        case .restore:
            return f.raw["id"] == nil ? .recall : .recallMark(try f.identifier())
        case .detail:
            return .zoom(f.raw["rect"] == nil ? .full : try f.rect())
        case .history:
            if let pages = f.raw["pages"] as? [Any] {
                try keys("pages")
                return .compareHistory(
                    try pages.map {
                        guard let n = Int(exactly: try Fields.numeric($0)) else { throw ProposalError("历史画面编号须为整数。") }
                        return n
                    })
            }
            try keys("page")
            return .inspectHistory(try f.number("page"))
        case .handoff:
            return .handoff(try f.string("text", max: 360))
        case .confirmIntent:
            return .verifyIntent(try f.string("text", max: 360))
        case .display:
            return .display(try f.number("index"))
        case .ask:
            return .ask(try f.string("text"))
        case .answer:
            if f.raw["at"] == nil { try keys("text") }
            return .answer(try f.string("text"))
        default: throw ProposalError("存在未支持的操作。")
        }
    }
    private static func readPin(_ f: Fields) throws -> Pin {
        try f.only("id rect shape ink text origin path life size parent background")
        var pin = Pin(
            area: try f.rect(), caption: try f.optional("text", max: 500) ?? "",
            style: try f.choice("shape") ?? .ring, ink: try f.choice("ink") ?? .blue,
            origin: f.raw["origin"] == nil ? nil : try f.point("origin"), id: try f.identifier())
        pin.lifetime = try f.choice("life") ?? .reading
        pin.lettering = try f.lettering() ?? .normal
        pin.attachedTo = try f.optional("parent", max: 60)
        try f.applyBackground(to:&pin)
        if let points = f.raw["path"] {
            guard let path = points as? [Any], (2...100).contains(path.count) else {
                throw ProposalError("线段须有 2 到 100 个点。")
            }
            pin.path = try path.map { try Fields.coordinates($0) }
        }
        return pin
    }
}

extension SailAction {
    fileprivate var endsRound: Bool {
        switch self {
        case .releasePressed, .ask, .zoom, .display, .inspectHistory, .compareHistory, .handoff, .verifyIntent,
            .awaitChange, .pause:
            return true
        default: return changesDesktop
        }
    }
}
extension Fields {
    func lettering() throws -> LetterSize? {
        guard let rawSize = raw["size"] else { return nil }
        if rawSize is String { return try choice("size") }
        guard let size = LetterSize.byPoints[try number("size")] else { throw ProposalError("不支持这个标注字号。") }
        return size
    }

    // Legacy compatible endpoints return a Boolean. Native calls may also
    // supply a named backplate. Reject misspellings instead of guessing.
    func backplate() throws -> (enabled:Bool?,ink:InkColor?) {
        if let name = raw["background"] as? String {
            if name == "none" { return (false,nil) }
            guard let ink = InkColor(rawValue:name) else { throw ProposalError("无效的标注底色。") }
            return (true,ink)
        }
        return (try boolean("background"),nil)
    }
    func applyBackground(to pin:inout Pin) throws {
        let style = try backplate()
        pin.background = style.enabled ?? true
        pin.plate = style.ink
    }
}
struct Fields {
    let raw: [String: Any]
    init(_ payload: Any) throws {
        guard let raw = payload as? [String: Any] else { throw ProposalError("缺少对象。") }
        self.raw = raw
    }
    private static let planHeader: Set<String> = ["title", "memo", "after", "steps", "sequence"]
    func onlyPlanHeader() throws {
        guard raw.keys.allSatisfy(Self.planHeader.contains) else {
            throw ProposalError("方案中有多余字段。此处只允许 title memo after steps sequence。")
        }
    }
    func only(_ names: String) throws {
        let allowed = Set(names.split(separator: " ").map(String.init))
        guard raw.keys.allSatisfy(allowed.contains) else {
            throw ProposalError("方案中有多余字段。此处只允许 " + names + "。")
        }
    }
    func string(_ k: String, max: Int = 5000, allowWhitespace: Bool = false) throws -> String {
        guard let value = raw[k] as? String, value.count <= max, allowWhitespace || !value.trimmed.isEmpty else {
            throw ProposalError("\(k) 不是有效的文字。")
        }
        return value
    }
    func identifier() throws -> String {
        let value = try string("id", max: 60)
        guard !value.contains(where: \.isWhitespace) else { throw ProposalError("标注编号中含有空格。") }
        return value
    }
    func optional(_ k: String, max: Int = 120) throws -> String? {
        raw[k] == nil ? nil : try string(k, max: max, allowWhitespace: true)
    }
    func choice<T: RawRepresentable>(_ key: String) throws -> T? where T.RawValue == String {
        guard let text = try optional(key) else { return nil }
        guard let value = T(rawValue: text) else { throw ProposalError("\(key) 的值无效。") }
        return value
    }
    func boolean(_ k: String) throws -> Bool? {
        guard let any = raw[k] else { return nil }
        guard let n = any as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else {
            throw ProposalError("\(k) 应为布尔值。")
        }
        return n.boolValue
    }
    static func numeric(_ value: Any?) throws -> Double {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else {
            throw ProposalError("缺少数值或坐标。")
        }
        return n.doubleValue
    }
    func number(_ k: String) throws -> Int {
        let value = try Self.numeric(raw[k])
        guard let n = Int(exactly: value) else { throw ProposalError("\(k) 必须是整数。") }
        return n
    }
    func point(_ key: String) throws -> Spot { try Self.coordinates(raw[key]) }
    static func coordinates(_ any: Any?) throws -> Spot {
        guard let n = any as? [Any], n.count == 2 else { throw ProposalError("坐标需要两个值。") }
        let p = Spot(try numeric(n[0]) / 1000, try numeric(n[1]) / 1000)
        guard p.valid else { throw ProposalError("坐标应在 0…1000 之间。") }
        return p
    }
    func rect() throws -> Patch {
        guard let n = raw["rect"] as? [Any], n.count == 4 else { throw ProposalError("区域需要左、上、宽、高。") }
        let values = try n.map { try Self.numeric($0) / 1000 }
        let area = Patch(values[0], values[1], values[2], values[3])
        guard area.valid else { throw ProposalError("矩形超出屏幕。") }
        return area
    }
}
