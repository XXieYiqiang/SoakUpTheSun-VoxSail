import Foundation

public enum LocateOperation: Hashable, Sendable {
    case click(Press, [Chord.Modifier])
    case activate
    case hover
    case mark(PenStyle, String)
    case drag(String)
}

public enum Instruction: Hashable, Sendable {
    case direct(PlanItem)
    case locate(String, LocateOperation)
    case holdPointer(Press, Int)
    case read

    public static func doAction(_ action: SailAction, reason: String = "") -> Instruction {
        .direct(PlanItem(action, reason: reason))
    }
    public var requiresWords: Bool {
        if case .direct = self { return false }
        return true
    }
    public var summary: String {
        switch self {
        case .direct(let step): return step.action.label
        case .locate(let text, _): return "定位「" + text + "」"
        case .holdPointer(let kind, let ms):
            return "在当前指针位置按住鼠标" + (kind == .secondary ? "右键" : "左键") + " \(ms) 毫秒"
        case .read: return "识别当前画面中的文字"
        }
    }
    public func resolve(_ words: [WordBox], mouse: Spot? = nil) throws -> PlanItem {
        switch self {
        case .direct(let action): return action
        case .holdPointer(let kind, let ms):
            guard let mouse, mouse.valid else { throw SailError("鼠标不在所选屏幕内，请先移动到长按位置。") }
            return PlanItem(.hold(.button(kind, mouse), ms))
        case .read:
            let text = words.prefix(120).map(\.text).joined(separator: "\n")
            guard !text.trimmed.isEmpty else { throw SailError("这块屏幕上没有识别到可读文字。") }
            return PlanItem(.answer(String(text.prefix(4000))))
        case .locate(let name, let op):
            let hit: WordBox
            if case .mark = op {
                hit = try WordLocator.locateMark(name, in: words)
            } else {
                hit = try WordLocator.locate(name, in: words, partial: op != .activate)
            }
            let p = hit.area.center
            let action: SailAction
            var reason = "找到「" + hit.text + "」"
            var uncertain = hit.requiresReview || hit.text.normalized != name.normalized
            switch op {
            case .activate:
                action = .click(p, .single)
            case .click(let press, let modifiers):
                action = modifiers.isEmpty ? .click(p, press) : .modifiedClick(p, modifiers)
            case .hover: action = .hover(p)
            case .drag(let to):
                let target = try WordLocator.locate(to, in: words)
                uncertain = uncertain || target.requiresReview || target.text.normalized != to.normalized
                reason += "，拖至「" + target.text + "」"
                action = .drag(p, target.area.center)
            case .mark(let drawing, let label):
                var pin = Pin(area: hit.area, caption: label, style: drawing)
                pin.lifetime = .pinned
                action = .paint([pin], replace: false, follow: true)
            }
            return PlanItem(
                action, reason: reason, needsPermission: uncertain && action.changesDesktop, target: hit.text)
        }
    }
}

public enum Commands {
    private static func annotationControl(_ text: String) -> Instruction? {
        switch ConversationCue.recognize(text) {
        case .dismiss: return .doAction(.erase(nil))
        case .recall: return .doAction(.recall)
        default: return nil
        }
    }

    /// A compound request is used locally only if all clauses can be parsed.
    /// Later clauses are located again after the page changes.
    public static func parse(_ text: String) throws -> [Instruction]? {
        let raw = text.trimmed
        guard !raw.isEmpty, raw.count <= 12_000 else { throw SailError("请用 1 到 12,000 个字描述任务。") }
        if let control = annotationControl(raw) { return [control] }
        let clauses = QuoteScanner.clauses(raw)
        guard !clauses.isEmpty else { return nil }
        var result: [Instruction] = []
        for part in clauses {
            // The scanner strips politeness and punctuation. Only a changed
            // clause can contain an annotation cue we haven't checked yet.
            if !part.utf8.elementsEqual(raw.utf8), let control = annotationControl(part) {
                result.append(control)
                continue
            }
            guard let items = try parseOne(part) else { return nil }
            result.append(contentsOf: items)
        }
        guard result.count <= 40 else { throw SailError("一次最多安排 40 个本地步骤，请分成两条指令。") }
        return result
    }

    private static func parseOne(_ value: String) throws -> [Instruction]? {
        let lower = value.normalized
        if ScreenReference.position(inNormalized: lower) != nil { return nil }
        func one(_ action: SailAction) -> [Instruction] { [.doAction(action)] }
        if let g = value.captures(#"(?:恢复标注|再显示标注|重看标注)\s*([a-zA-Z0-9_\u4e00-\u9fa5-]{1,60})"#) {
            return one(.recallMark(g[1]))
        }
        if let g = lower.captures(#"(?:对比|比较|回看)第?(\d{1,4})张?(?:和|与|、)第?(\d{1,4})张?(?:画面|屏幕|截图)?"#),
            let first = Int(g[1]), let second = Int(g[2])
        {
            return one(.compareHistory([first, second]))
        }
        if ["等我操作", "等我完成", "我来这一步", "等我操作完"].contains(lower) {
            return one(.handoff("请完成这一步，或点「下一步」。"))
        }
        if ["读屏", "读一下屏幕", "提取文字", "识别画面文字", "识别屏幕文字", "屏幕文字", "readscreen"].contains(lower) { return [.read] }
        if ["等画面变化", "等待画面更新", "等待加载完成", "等待屏幕变化"].contains(lower) { return one(.awaitChange(30)) }
        if let g = value.captures(#"(?:在\s*)?(Safari|Chrome|谷歌浏览器|浏览器|火狐|Edge)\s*(?:中|里|上)?\s*(?:搜索|搜一下|查找)\s*(.+)"#) {
            let query = g[2].unquoted
            guard !query.trimmed.isEmpty && !query.contains("\n") else { return nil }
            return [
                .doAction(.launch(g[1])), .doAction(.key(try Chord("cmd+l"))),
                .doAction(.text(query)),
                .direct(PlanItem(.key(try Chord("return")), reason: "提交搜索关键词", needsPermission: true)),
            ]
        }
        if let g = lower.captures(#"(?:查看|切换到|换到|看|切到)?第?([1-9一二三四五六七八九])(?:块|号|个)?屏(?:幕)?"#) {
            let i = Int(g[1]) ?? (Array("一二三四五六七八九").firstIndex(of: g[1].first!) ?? 0) + 1
            return one(.display(i))
        }
        if let g = lower.captures(#"(?:查看|切换到|换到|看|切到)?(?:屏幕|显示器)([1-9])"#), let index = Int(g[1]) {
            return one(.display(index))
        }
        if let g = value.captures(#"(?:打开|启动|切到|切换到|运行|open\s+|launch\s+)\s*(.+)"#) {
            let app = g[1].unquoted
            if ScreenReference.isPosition(app) || app.count > 60
                || app.hasAny([
                    "文件夹", "这个", "那个", "网页", "窗口", "菜单", "网站", "桌面", "链接", "，", ",", "。", "然后", "并", "再帮", "里的", "后",
                    "的", "一下", "不要", "取消", "别", "搜索", "查一下", "搜一下", "并且", "帮我", "/", "\\", ":", "\n", "；", ";",
                ])
            {
                return nil
            }
            return one(.launch(app))
        }
        if let rest = value.droppingOne(SpeechLexicon.dictation) {
            let text = try dictatedValue(String(rest.drop(while: { "：:".contains($0) })).trimmed)
            guard !text.isEmpty else { throw SailError("请输入要写入的内容。") }
            return one(.text(text))
        }
        if ["把", "将", "给", "找到"].contains(where: value.hasPrefix),
            let g = value.captures(
                #"(?:把|将|给|找到)\s*([^，,。；;\n\r]{1,80}?)\s*(?:[,，]?\s*把它\s*)?(圈出来|圈起来|圈一下|画个圈|框出来|框起来|标出来|标记出来)吧?"#)
        {
            let target = g[1].trimmed.unquoted
            guard !target.isEmpty, !["它", "这个", "那个"].contains(target) else { return nil }
            return [.locate(target, .mark(g[2].hasPrefix("框") ? .box : .ring, target))]
        }
        if let g = value.captures(
            #"(?:标出|标记|圈出|圈一下|框出|指向|划线|找到|指出|highlight\s+|mark\s+)\s*(.+?)(?:(?:并写上|并注明|，写上|写上)\s*(.+))?"#)
        {
            let target = g[1].unquoted
            let style: PenStyle =
                value.hasPrefix("框") ? .box : value.hasPrefix("指") ? .pointer : value.hasPrefix("划") ? .line : .ring
            let caption = g[2].unquoted.nilIfEmpty ?? target
            if let p = point(target) {
                guard p.valid else { throw SailError("标注位置超出屏幕。") }
                var pin = Pin(area: Patch(around: p, width: 0.055, height: 0.048), caption: g[2].unquoted, style: style)
                pin.lifetime = .pinned
                return one(.paint([pin], replace: false, follow: true))
            }
            return [.locate(target, .mark(style, caption))]
        }
        if let g = value.captures(#"(?:将|把|从)?\s*(.+?)\s*(?:拖动到|拖到|拖至)\s*(.+)"#) {
            let start = g[1].unquoted
            let end = g[2].unquoted
            if let a = point(start), let b = point(end) { return one(.drag(a, b)) }
            return [.locate(start, .drag(end))]
        }
        if let g = value.captures(
            #"(?:(?:按住\s*)?(command|cmd|shift|option|control|⌘|⇧|⌥|⌃)\s*)?(双击|右键点击|右键点按|右击|右键|单击|点击|点按|点一下|点开|移动到|移到|悬停在|click\s+|double click\s+|right click\s+|hover\s+)\s*(.+)"#
        ) {
            let name = g[3].unquoted
            let verb = g[2].normalized
            let hover = ["移动到", "移到", "悬停在", "hover"].contains(verb)
            let press: Press =
                ["双击", "doubleclick"].contains(verb)
                ? .double : ["右键", "右击", "右键点击", "右键点按", "rightclick"].contains(verb) ? .secondary : .single
            let mods = g[1].isEmpty ? [] : try Chord(g[1] + (g[1].count == 1 ? "a" : "+a")).modifiers
            if !mods.isEmpty && (hover || press != .single) { return nil }
            if let p = point(name) {
                if hover { return one(.hover(p)) }
                return one(mods.isEmpty ? .click(p, press) : .modifiedClick(p, mods))
            }
            return [.locate(name, hover ? .hover : .click(press, mods))]
        }
        // The count and directional scroll verb must both be explicit before
        // considering a homophone of 行. Do not rewrite input text or labels.
        if let g = value.captures(#"(?:往|向)(上|下)(?:滚动|滑动)\s*(\d{1,3}|[一二两三四五六七八九十]{1,3})\s*[形型]"#),
            let lines = count(g[2]), (1...100).contains(lines)
        {
            return one(.scroll(g[1] == "下" ? -lines : lines, nil))
        }
        if let g = value.captures(#"(?:往|向)?(上|下)(?:滚动|滚|滑动|滑|翻)?\s*(\d{1,3}|[零一二两三四五六七八九十]{1,3})?\s*(?:行|格|下|页)?"#),
            lower.count > 1
        {
            guard let number = g[2].isEmpty ? 1 : count(g[2]) else { return nil }
            let lines = value.contains("页") ? number * 14 : (g[2].isEmpty ? 6 : number)
            return one(.scroll(g[1] == "下" ? -lines : lines, nil))
        }
        if let g = value.captures(#"(?:滚动|滚|scroll\s*)\s*(?:向)?(上|下|up|down)\s*(\d{1,3})?\s*(?:行|格|下)?"#) {
            return one(.scroll((["down", "下"].contains(g[1].lowercased()) ? -1 : 1) * (Int(g[2]) ?? 6), nil))
        }
        if let g = value.captures(#"按住\s*(.+?)\s*(\d+(?:\.\d+)?)\s*秒"#) {
            let ms = try duration(g[2])
            guard ms <= 10000 else { throw SailError("长按时间不能超过十秒。") }
            if g[1].contains("鼠标") {
                guard ["鼠标左键", "鼠标右键"].contains(g[1]) else { return nil }
                return [.holdPointer(g[1].contains("右") ? .secondary : .single, ms)]
            }
            if let m = Chord.Modifier.allCases.first(where: { $0.rawValue == g[1].normalized || $0.glyph == g[1] }) {
                return one(.hold(.modifier(m), ms))
            }
            return one(.hold(.combo(try Chord(g[1])), ms))
        }
        if let g = value.captures(#"(?:等|等待|暂停|wait\s+)\s*(\d+(?:\.\d+)?)\s*(秒|s|秒钟)"#) {
            return one(.pause(try duration(g[1])))
        }
        if let g = lower.captures(#"回看第?(\d{1,3})(?:步|张|帧)(?:画面)?"#), let n = Int(g[1]) {
            return one(.inspectHistory(n))
        }
        if let key = shortcuts[lower] { return one(.key(try Chord(key))) }
        if let k = value.droppingOne(["按下快捷键", "快捷键", "按下", "按一下", "按", "press "]), !k.isEmpty {
            guard let chord = try? Chord(k.unquoted) else { return nil }
            return one(.key(chord))
        }
        if let chord = try? Chord(value), !chord.modifiers.isEmpty { return one(.key(chord)) }
        return nil
    }

    private static let shortcuts = [
        "全选": "cmd+a", "复制": "cmd+c", "剪切": "cmd+x", "粘贴": "cmd+v", "撤销": "cmd+z",
        "重做": "cmd+shift+z", "保存": "cmd+s", "新建标签页": "cmd+t", "刷新": "cmd+r",
        "回车": "return", "换行": "return", "按回车": "return", "退格": "delete", "新建窗口": "cmd+n",
    ]

    private static let digits = Array("零一二三四五六七八九")

    private static func dictatedValue(_ input: String) throws -> String {
        guard let first = input.first, QuoteScanner.pairs[first] != nil else { return input }
        guard let end = QuoteScanner.closing(in: input, at: input.startIndex) else {
            throw SailError("请补全要输入的正文和引号。")
        }
        let value = String(input[input.index(after: input.startIndex)..<end])
        let suffix = String(input[input.index(after: end)...]).trimmed
        guard !suffix.isEmpty else { return value }
        guard let match = suffix.captures(#"([零一二两三四五六七八九十\d]{1,5})\s*个\s*字"#),
              let number = count(match[1]) else {
            throw SailError("没能分清引号后的内容。请把完整正文放进一对引号，后续操作用「然后」隔开。")
        }
        guard value.count == number else { throw SailError("引号内的正文与指定字数不符。请核对后重试。") }
        return value
    }

    static func count(_ text: String) -> Int? {
        if let n = Int(text), text.first?.isNumber == true { return n }
        if text == "两" { return 2 }
        if text.count == 1, let digit = text.first, let n = digits.firstIndex(of: digit) { return n }
        let parts = text.components(separatedBy: "十")
        guard parts.count == 2, parts.allSatisfy({ $0.count <= 1 }) else { return nil }
        // Only an omitted digit has an implicit value. An unrecognized
        // digit must never authorize repeated clicks or tab closures.
        func digit(_ part: String, omitted: Int) -> Int? {
            guard let c = part.first else { return omitted }
            return digits.dropFirst().firstIndex(of: c)
        }
        guard let left = digit(parts[0], omitted: 1), let right = digit(parts[1], omitted: 0) else { return nil }
        return left * 10 + right
    }

    private static func duration(_ n: String) throws -> Int {
        guard let seconds = Double(n), (0.03...60).contains(seconds) else { throw SailError("持续时间须在 0.03 到 60 秒内。") }
        return Int((seconds * 1000).rounded())
    }

    public static func point(_ text: String) -> Spot? {
        if ["中央", "中心", "屏幕中间", "屏幕中央", "屏幕中心", "center"].contains(text.normalized) { return Spot(0.5, 0.5) }
        if let g = text.captures(#"[\(（]?\s*(\d{1,3}(?:\.\d+)?)%\s*[,，、 ]\s*(\d{1,3}(?:\.\d+)?)%\s*[\)）]?"#),
            let x = Double(g[1]), let y = Double(g[2])
        {
            return Spot(x / 100, y / 100)
        }
        return nil
    }
}
