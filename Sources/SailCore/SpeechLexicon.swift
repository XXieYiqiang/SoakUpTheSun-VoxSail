import Foundation

/// Immutable, longest-match prefix index. The indices returned by lookup
/// belong to the original string, so payloads need no lowercasing or retyping.
struct SpeechIndex<Value: Sendable>: Sendable {
    private struct Node: Sendable {
        var next: [Character: Int] = [:]
        var terminal: Value?
    }
    private let nodes: [Node]

    init(_ entries: [(Value, [String])]) {
        var table = [Node()]
        for (value, spellings) in entries {
            for spelling in spellings where !spelling.isEmpty {
                var i = 0
                for c in spelling {
                    if let j = table[i].next[c] {
                        i = j
                    } else {
                        let j = table.count
                        table[i].next[c] = j
                        table.append(Node())
                        i = j
                    }
                }
                table[i].terminal = value
            }
        }
        nodes = table
    }

    func match(_ tail: Substring) -> (kind: Value, word: Substring)? {
        var i = 0
        var end = tail.startIndex
        var best: (Value, Substring)?
        while end < tail.endIndex, let j = nodes[i].next[tail[end]] {
            i = j
            end = tail.index(after: end)
            if let value = nodes[i].terminal { best = (value, tail[..<end]) }
        }
        return best
    }

    func begins(_ value: String) -> Bool { match(value[...]) != nil }
}

enum SpeechLexicon {
    /// An unconditional release is local even when Live is disconnected.
    /// Match the complete object so a quoted button or app name cannot brake.
    private static func emergency(_ words: String) -> Bool {
        switch words {
        case "别动", "别做了", "急停", "立即停止操作", "停止所有操作", "全部停下", "stop", "stopnow":
            return true
        case _ where words.first == "停":
            switch words.dropFirst() {
            case "", "止", "下", "一下", "止一下", "一停": return true
            default: return false
            }
        case _ where words.hasPrefix("松开") || words.hasPrefix("释放"):
            let target = words.dropFirst(2)
            if target.isEmpty { return words.hasPrefix("松开") }
            switch target {
            case "按键", "鼠标", "鼠标键", "所有按键", "鼠标和键盘", "键盘和鼠标": return true
            default: return false
            }
        default: return false
        }
    }

    /// Press-to-talk tickets are withdrawn as a group. Once released, no
    /// partial transcript from that group may start the next task.
    static func pressControl(_ text: String) -> HeldDirective? {
        if emergency(text) { return .stop }
        switch text {
        case "取消", "住手", "别再做", "别再动": return .withdraw
        default: break
        }
        var tail = text[...]
        if tail.hasPrefix("赶快") { tail = tail.dropFirst(2) }
        else if tail.first == "先" || tail.first == "快" { tail = tail.dropFirst() }
        guard tail.first == "停" else { return nil }
        if tail.allSatisfy({ $0 == "停" }) { return .withdraw }
        switch tail.dropFirst() {
        case "下", "下来", "一下", "一停", "一会", "一会儿", "止": return .withdraw
        default: return nil
        }
    }

    // Review is deliberately a closed vocabulary. It never inherits optional
    // particles, politeness prefixes or aliases from the action grammar.
    static let review: [String: SpokenStepReview.Answer] = [
        "确认这一步": .confirm, "确认执行这一步": .confirm, "确认执行": .confirm, "确认操作": .confirm, "确认": .confirm,
        "不确认": .refuse, "不要执行": .refuse, "取消这一步": .refuse, "取消操作": .refuse, "不要这一步": .refuse
    ]

    private static let cues: [String: ConversationCue] = {
        let rows: [(ConversationCue, [String])] = [
            (.pause, ["等一下", "稍等", "等一等", "暂停", "暂停一下", "暂停任务", "先暂停", "先停一下",
                      "等等", "先别动", "先别", "等一会", "pause"]),
            (.resume, ["继续", "继续吧", "接着做", "恢复", "继续执行", "继续刚才的任务", "resume", "continue"]),
            (.approve, ["确认", "确认执行", "同意执行", "执行这一步", "确认这一步", "confirm", "approve"]),
            (.decline, ["不要", "取消", "取消吧", "算了", "不用了", "不确认", "不执行", "取消操作", "拒绝", "不行",
                        "先不要", "不要执行", "no", "cancel"]),
            (.next, ["下一步", "我点好了", "完成这一步", "我做好了", "next"]),
            (.dismiss, ["清空标注", "清除标注", "去掉标注", "擦掉", "擦掉标记", "清除标记", "清空画面", "clearmarks"]),
            (.recall, ["刚才说了什么", "再显示一次", "再看一遍", "重看标注", "显示刚才的标注", "showagain"])
        ]
        return Dictionary(uniqueKeysWithValues: rows.flatMap { value, forms in forms.map { ($0, value) } })
    }()

    static let separators = "，,。！!、；;."
    static let edge = CharacterSet(charactersIn: separators)

    /// Whole-utterance controls. Task cancellation must leave the call open.
    /// A withdrawal only cancels an unissued request. Neither means undo.
    enum Ending { case emergency, task, call, withdraw }
    private static let courtesyWords = ["请你", "请", "麻烦你", "麻烦", "拜托你", "拜托"]
    private static let helperWords = ["帮我", "替我", "给我", "帮忙"]
    static let addresses = courtesyWords + helperWords
    private static let courtesy = SpeechIndex([(true, courtesyWords)])
    private static let helper = SpeechIndex([(true, helperWords)])
    private static let urgency = SpeechIndex([(true, ["现在就", "现在", "马上", "立即", "立刻", "紧急", "赶紧"])])
    private static let qualifier = SpeechIndex([(true, [
        "当前", "这次", "本次", "这个", "这项", "这一项", "这一个", "刚才", "手头", "正在执行", "正在进行"
    ])])
    private static let object = SpeechIndex<Ending>([
        (.task, ["任务", "操作"]), (.call, ["通话", "对话", "语音通话", "共享", "屏幕共享", "看屏"])
    ])
    private static let verb = SpeechIndex([(true, [
        "结束", "停止", "终止", "停掉", "停下", "取消", "挂断", "挂掉", "关闭", "关掉", "断开"
    ])])
    private static let endingHeads = Set("停别松释急全挂关断终结撤取先请麻拜帮给替现马立紧赶把将这上刚嗯哦呃额哎诶")
    static let particles = Set("吧啊呀哦啦嘛哈喽咯呗")
    /// Match complete clauses. A wait may follow an unfinished-speech
    /// preface, but a trailing object or a new verb changes its meaning.
    static func pauseClause(_ text: String) -> Bool {
        guard text.utf8.count <= 160 else { return false }
        var clause = text.normalized.components(separatedBy: edge).joined()
        guard (1...32).contains(clause.count) else { return false }
        while let last = clause.last, particles.contains(last) { clause.removeLast() }
        if let split = clause.captures(#"(?:我|人家)?(?:这边)?(?:都|还|尚)?没(?:有)?(?:说|讲|念|表达)完[呢啊]?(.*)"#) {
            clause = split[1]
            if clause.isEmpty { return true }
        }
        return clause.captures(#"(?:麻烦|请|你|现在|先|暂时){0,4}(?:暂停|停下?|稍等|等等|等一下|等一等|等会儿?|等一会儿?|别(?:做|动|急|操作|执行|继续)?|不要继续)(?:一下|一会儿?|当前任务|任务|操作)?"#) != nil
    }
    static let filler = Set("嗯哦呃额哎诶噢唔啊")

    // Only whole response particles are disposable. A negative answer,
    // discarded noun or quoted fragment must never expose a new command.
    static func acknowledgement(_ input:String) -> Bool {
        let parts = input.normalized.split { separators.contains($0) || $0.isWhitespace }
        return !parts.isEmpty && parts.allSatisfy { part in
            let word = part.drop(while:filler.contains)
            return word.isEmpty || ["是","是的","对的","好的","ok"].contains(String(word)) ||
                (word.first == "对" || word.first == "好") && word.allSatisfy { $0 == word.first }
        }
    }
    private static let breath = Set("，,、")

    /// Only the suffix of a non-literal, already admitted spelling can be
    /// treated as particles. Never strip them from a typed or quoted value.
    static func trailingSpeech(_ text: Substring, after prefix: String) -> Bool {
        guard !text.isEmpty else { return false }
        // A detached hesitation after a clause is not a new query suffix.
        // Without a separator the syllable can be part of the target.
        let separated = text.drop(while: \.isWhitespace)
        if let first = separated.first, "，,。；;".contains(first),
           separated.dropFirst().allSatisfy({ $0.isWhitespace || filler.contains($0) || "噢唔，,。".contains($0) }) {
            return true
        }
        var tail = text
        while let c = tail.first, c.isWhitespace || particles.contains(c) || filler.contains(c)
                || "了呢，。！？、,.!?…～~".contains(c) { tail = tail.dropFirst() }
        if tail.isEmpty { return true }
        guard !prefix.hasAny(["搜索", "查找", "检索", "搜一下"]), consume(thanks, &tail) else { return false }
        return tail.allSatisfy {
            $0.isWhitespace || particles.contains($0) || "，。！,.!".contains($0)
        }
    }

    private static func consume(_ words: SpeechIndex<Bool>, _ text: inout Substring) -> Bool {
        guard let match = words.match(text) else { return false }
        text = text[match.word.endIndex...].drop(while: breath.contains)
        return true
    }

    // A target is mandatory unless the phrase is itself an established brake.
    // Match both “停掉这个任务” and “把这个任务停掉” without scanning inside
    // a button label, a reported sentence, or the value of a search command.
    private static func scopedStop(_ text: Substring) -> Ending? {
        var remaining = text
        let objectFirst = remaining.first == "把" || remaining.first == "将"
        if objectFirst { remaining = remaining.dropFirst() }
        let action = objectFirst ? nil : verb.match(remaining)
        guard objectFirst || action != nil else { return nil }
        if let action { remaining = remaining[action.word.endIndex...] }
        if let modifier = qualifier.match(remaining) {
            remaining = remaining[modifier.word.endIndex...]
            if remaining.first == "的" { remaining = remaining.dropFirst() }
        }
        guard let target = object.match(remaining) else { return nil }
        remaining = remaining[target.word.endIndex...]
        guard let operation = action ?? verb.match(remaining) else { return nil }
        if action == nil { remaining = remaining[operation.word.endIndex...] }
        guard remaining.isEmpty else { return nil }
        switch operation.word {
        case "取消": return target.word == "任务" ? .task : nil
        case "挂断", "挂掉", "断开", "关闭", "关掉": return target.kind == .call ? .call : nil
        default: return target.kind
        }
    }

    private static func phraseEnding(_ key: String) -> Ending? {
        if emergency(key) { return .emergency }
        guard let first = key.first, endingHeads.contains(first) else { return nil }
        var phrase = key[...]
        if filler.contains(first) { phrase = phrase.dropFirst().drop(while: breath.contains) }
        _ = consume(courtesy, &phrase)
        _ = consume(helper, &phrase)
        _ = consume(urgency, &phrase)
        while let c = phrase.last, particles.contains(c) { phrase = phrase.dropLast() }
        if phrase.hasSuffix("一下"), phrase.count > 3, !phrase.hasSuffix("停一下") {
            phrase = phrase.dropLast(2)
        }
        if emergency(String(phrase)) { return .emergency }
        if ["挂断", "挂掉"].contains(phrase) { return .call }
        if phrase.hasPrefix("先") { phrase = phrase.dropFirst() }
        if let scope = scopedStop(phrase) { return scope }
        // A bare “撤销” remains an application action. Retract only speech.
        if phrase.hasPrefix("撤回") || phrase.hasPrefix("取消") || phrase.hasPrefix("把")
            || phrase.hasPrefix("刚才") || phrase.hasPrefix("上") || phrase.hasPrefix("这") {
            let request = "(?:刚才的?|上|这)(?:那|这)?(?:一)?(?:句话?|条(?:指令|请求)|个请求)"
            if String(phrase).captures("(?:撤回|取消)" + request + "|把?" + request + "(?:撤回|作废|不算了?)") != nil {
                return .withdraw
            }
        }
        return nil
    }

    // Explicit end points may also name the same finish action in other
    // listening modes. Keep acknowledgements and politeness out of that set.
    static let explicitClosings: [String] = {
        var forms = ["到此为止"]
        for limit in ["就到", "先到", "今天先到"] {
            forms.append(contentsOf: [limit + "这儿", limit + "这里", limit + "这"])
        }
        return forms
    }()
    private static let completion: SpeechIndex<Bool> = {
        var forms = ["搞定", "就这样", "先这样"] + explicitClosings
        for stem in ["好", "行", "可以", "没事", "搞定", "完成", "弄好", "办好"] {
            forms.append(contentsOf: [stem + "了", stem + "啦"])
        }
        return SpeechIndex([(true,forms)])
    }()
    private static let thanks = SpeechIndex([(true, ["谢谢你", "谢谢", "多谢", "多谢你", "辛苦了", "辛苦你了"])])
    static func isClosing(_ phrase: String) -> Bool {
        var rest = phrase[...]
        let finished = consume(completion, &rest)
        while let first = rest.first, particles.contains(first) { rest = rest.dropFirst() }
        if rest.isEmpty { return finished }
        return consume(thanks, &rest) && rest.allSatisfy(particles.contains)
    }

    private static let breaks = Set(separators)
    private static func reinforcedStop(_ key: String) -> Ending? {
        guard let first = key.first, endingHeads.contains(first) || first == "s",
              let end = key.firstIndex(where: breaks.contains),
              let target = phraseEnding(String(key[..<end])), target != .withdraw else { return nil }
        // Never concatenate arbitrary clauses. “停，先别动” reinforces the
        // first target, whereas “停止任务，然后继续” is not a terminal cue.
        for part in key[end...].split(whereSeparator: breaks.contains) {
            let word = String(part)
            if let cue = cues[word], cue == .pause || cue == .decline { continue }
            guard let other = phraseEnding(word), other == target || other == .emergency else { return nil }
        }
        return target
    }

    private static func key(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.utf8.count <= 256, !raw.contains(where: \.isNewline) else { return nil }
        // Keep quotes and question marks. They distinguish labels from orders.
        return raw.normalized.trimmingCharacters(in: edge)
    }

    static func ending(_ raw: String) -> Ending? {
        guard let key = key(raw) else { return nil }
        return phraseEnding(key) ?? reinforcedStop(key)
    }

    static func cue(_ raw: String) -> ConversationCue? {
        if emergency(raw) { return .stop }
        if let matched = cues[raw] { return matched }
        if raw.utf8.count <= 256, reinforcedStop(raw) != nil { return .stop }
        guard let key = key(raw) else { return nil }
        if let cue = cues[key] { return cue }
        // Particles can soften a brake, never grant approval or resume work.
        if let last = key.last, particles.contains(last) {
            var bare = key[...]
            while let c = bare.last, particles.contains(c) { bare = bare.dropLast() }
            if let cue = cues[String(bare)], cue == .pause || cue == .decline { return cue }
        }
        switch phraseEnding(key) {
        case .task, .call, .emergency: return .stop
        case .withdraw: return .decline
        case nil: return key != raw && reinforcedStop(key) != nil ? .stop : nil
        }
    }

    static let links = ["然后再", "之后再", "接下来", "接下去", "随后", "接着再", "紧接着", "接着", "然后",
                        "并且", "之后", "再帮我", "再", "顺便", "同时"]
    static let link = SpeechIndex([(true, links)])
    static let commands = [
        "打开", "启动", "运行", "标出", "标记", "点击", "点按", "点一下", "点开", "双击", "右击", "右键",
        "输入", "打字", "写入", "键入", "搜索", "按", "滚", "向上", "向下", "往上", "往下",
        "圈", "指", "移动", "移到", "拖", "等", "画", "清除", "回车", "添加", "切换", "切到", "查找", "再",
        "单击", "读屏", "对比", "比较", "回看第", "把「", "把“", "提取文字", "选择", "查看", "返回", "回到",
        "撤销", "重做", "关闭", "复制", "粘贴", "全选", "保存", "open ", "type ", "click ", "press "
    ]
    // Match the same case-insensitive English typing verb as Commands.
    // Expand just this four-letter prefix once, never fold the user's value
    // or make the general clause separators case-insensitive.
    private static let typeForms: [String] = "type".reduce([""]) { prefixes, letter in
        prefixes.flatMap { [$0 + String(letter), $0 + letter.uppercased()] }
    }.map { $0 + " " }
    static let command = SpeechIndex([(true, commands + typeForms)])
    static let dictation = ["输入文字", "输入", "打字", "写入", "键入", "type "]
    static let literalHeads = dictation + typeForms + ["写下", "写上", "填入", "粘贴", "听写", "改名为", "搜索词"]
    static let literal = SpeechIndex([(true, literalHeads + ["「", "『", "“", "\"", "‘", "《"])])

    static func containsLiteral(_ text: String) -> Bool {
        text.indices.contains { literal.match(text[$0...]) != nil }
    }

    enum Token: Sendable {
        case link, dictate, mention, query, target, brake, revise, change, contrast, negative
    }
    static let brakes = [
        "先别", "别点", "别按", "别动", "先不要", "先停下", "先停一下", "等一下", "等一等", "等等", "稍等",
        "停下", "停一下", "停止", "暂停", "算了", "取消", "不要", "不用了", "别执行", "先不", "别操作"
    ]
    // The recognizer can repeat a syllable at a hesitation. These forms
    // are meaningful only as a separate interjection, never inside a value.
    static let isolatedCorrections = ["哦","噢","啊","呃",""].flatMap { prefix in
        (prefix.isEmpty ? ["不不","不不不"] : ["不","不不","不不不"]).map { prefix + $0 }
    }
    static let revisions = ["不对", "弄错了", "说错", "说错了", "我说错了", "搞错了", "口误", "改口", "哦不对","噢不对"] + isolatedCorrections
    static let changes = ["改成", "改为", "改用", "换成", "换为", "还是", "应该是", "而是"]
    static let corrections = SpeechIndex([(true, brakes + revisions + changes + ["不是"])])
    static let replacement = SpeechIndex([(true, commands + changes + [
        "去", "请", "帮我", "给我", "选", "点", "搜", "看", "找", "换一个", "换一个吧", "换个", "重新", "换另一", "重来"
    ])])
    private static let interruptStarts = Set((brakes + revisions + changes +
        ["不是", "禁止", "不必", "不想", "不需要", "暂时别", "别再", "不要再"]).compactMap(\.first))

    static func mayInterrupt(_ text: Substring) -> Bool {
        text.contains { interruptStarts.contains($0) }
    }

    static func controlSpelling(_ text: String) -> String {
        guard text.contains(where: \.isWhitespace) else { return text }
        // Join ASR-spaced Chinese syllables without erasing the delimiters
        // of an English verb, even in a sentence containing an app name.
        var result = ""
        result.reserveCapacity(text.utf8.count)
        var space = false
        for c in text {
            if c.isWhitespace { space = true; continue }
            if space, let previous = result.last, previous.isASCII || c.isASCII { result.append(" ") }
            space = false
            result.append(c)
        }
        return result
    }

    static let token = SpeechIndex<Token>([
        (.link, links + [" and then ", " then "]),
        (.dictate, literalHeads + ["复制", "叫做"]),
        (.mention, ["他说", "她说", "他们说", "她们说", "说的是", "举例", "比如说", "我说过",
                    "听他说", "有人说", "同事说", "朋友说", "对方说", "他刚才说", "她刚才说", "举个例子"]),
        (.query, ["搜索", "搜一下", "查找", "检索", "搜索一下", "搜一搜"]),
        (.target, ["点击", "点按", "打开", "点开", "单击", "双击", "按下", "选择", "点一下", "选中", "点", "按",
                   "移动到", "移到", "悬停在", "右击", "右键", "右键点击", "右键点按",
                   "标出", "标记", "圈出", "圈一下", "框出", "指向", "划线", "找到", "指出",
                   "click ", "hover ", "highlight ", "mark "]),
        (.brake, brakes), (.revise, revisions + [", no, ", " actually, "]),
        (.change, changes), (.contrast, ["不是"]), (.negative, ["禁止", "不必", "不想", "不需要", "暂时别", "别再", "不要再"])
    ])
}
