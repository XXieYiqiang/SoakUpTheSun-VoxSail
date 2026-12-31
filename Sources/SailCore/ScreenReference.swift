import Foundation

/// An ordinal describes a position on the user's current page. It cannot
/// identify an installed application, even if its spelling matches one.
public enum ScreenReference {
    /// A repeated drawing verb at the end of the same utterance can
    /// arrive as several spelling updates after its target is on screen.
    /// The prefix must already contain that shape and the entire subject.
    /// No new object, modifier, additional mark or correction is consumed.
    static func repeatsDrawingVerb(_ words:String, after prior:String) -> Bool {
        guard words.count <= 640, !prior.isEmpty, words.hasPrefix(prior), words.count > prior.count,
              !words.contains(where:\.isNewline), !LiveRevision.literal(words), !Boundary.sensitive(words),
              let boundary = words.lastIndex(where:{ "，,。；;".contains($0) }) else { return false }
        let subject = String(words[..<boundary]).trimmed
        guard prior.trimmed.hasPrefix(subject), requestsAnnotation(subject),
              !subject.hasAny(["如果","或者","还是","不用","别","不要","改成","并且","然后","取消","再来","再画","另外"]),
              !subject.contains(where:{ "「」“”\"".contains($0) }) else { return false }
        let end = String(words[words.index(after:boundary)...]).normalized
        guard let verb = end.captures(#"(?:请你|请|你)?(?:帮我|给我)?(圈|框|标)(?:出(?:来)?|一下|起来)?(?:吧|啊|呀|呢)?[。!！]?"#)?[1],
              let front = SpokenContinuation.afterLead(subject).captures(#"(圈|框|标)(?:出来|起来|出|一下)(?:啊|吧|呀|呢)?[,，]?(.{2,120})"#),
              front[1] == verb, !front[2].trimmingCharacters(in:SpeechLexicon.edge).isEmpty,
              !front[2].hasAny(["点击","打开","搜索","输入","切换","圈出","标出","框出","画框","箭头","画线"]) else { return false }
        return true
    }

    /// A request to leave a visible result has a different completion
    /// condition from a question about the screen. Never infer it from
    /// quoted text, a search term or an instruction to remove old marks.
    static func requestsAnnotation(_ goal: String) -> Bool {
        let words = RequestContinuity.latest(goal)
        guard !words.isEmpty, !LiveRevision.literal(words), !Boundary.sensitive(words),
              !LocalIntent.isAsideOrRefusal(words), VoiceMarkRequest(words) == nil else { return false }
        let key = words.normalized.trimmingCharacters(in:SpeechLexicon.edge)
        let tokens = ["圈出", "圈一下", "圈起来", "圈上", "框出", "框起来", "标出", "标一下",
                      "画圈", "画框", "画箭头", "画线", "划线", "标记一下", "高亮显示"]
        guard let start = tokens.compactMap({ key.range(of:$0, options:.backwards)?.lowerBound }).max() else {
            return false
        }
        let head = String(key[..<start])
        let rest = String(key[start...])
        guard !rest.hasAny(["圈出的", "标出的", "画圈的", "圈起来的", "框出的", "怎么画"]),
              !head.hasAny(["不要", "不用", "别再", "不需要", "取消", "清除", "去掉", "擦掉", "如何", "怎么"]),
              !head.hasSuffix("别"), !head.hasSuffix("不") else { return false }
        let actionHead = head.replacingOccurrences(of:"播放量",with:"").replacingOccurrences(of:"播放次数",with:"")
            .replacingOccurrences(of:"搜索结果",with:"")
        if actionHead.hasAny(["搜索","搜一下","输入","写入","查找","查一下","播放"]),
           !head.hasAny(["然后","之后","并且","再把","接着","帮我把","并将","并把","，",","]),
           !head.hasSuffix("并") && !head.hasSuffix("再") { return false }
        return true
    }
    static func isPosition(_ value: String) -> Bool {
        let noun = value.normalized.trimmingCharacters(in: .punctuationCharacters)
        return noun.captures(#"(?:列表中|列表里|上面|下面|页面上|搜索到|搜到|结果里|结果中|这里|里面|其中|最上面|最下面|左边|右边|当前页|刚才|刚才那个|的|在|显示|搜索结果|一下){0,6}(?:(?:倒数)?第[零〇一二两三四五六七八九十百千\d]{1,6}|最前|最后|首|头|上|下|这|那|最上面|最下面|左边|右边)(?:一)?(?:个|条|项|行|篇|张|列|页|款|位|部|幅|段|支|名|排)(?:的)?(?:结果|搜索结果|搜(?:索)?(?:到|出|出来)的结果|视频|链接|网页|页面|网站|选项|文件|文件夹|按钮|应用|图片|标签|标签页|商品|窗口|文档|帖子|新闻|文章|卡片|项目|图标|网址|软件|匹配项|内容|记录)?(?:吧|呀|啊|试试|看看)?"#) != nil
            || noun.captures(#"(?:搜索结果|链接|网页|结果|标签页|应用|选项|视频|文件|文件夹)?(?:倒数)?第[一二两三四五六七八九十百\d]{1,5}(?:个|项|条|行|页|名)?(?:吧|呀|啊)?"#) != nil
    }
    /// A numbered item with no head noun can stand alone, or acquire a
    /// different scope in the next delta. Do not equate tabs with results.
    static func bareOrdinal(_ words: String) -> Bool {
        guard words.contains("第"), let noun = position(in:words) else { return false }
        return noun.captures(#"(?:倒数)?第[零〇一二两三四五六七八九十百千\d]{1,6}(?:个|条|项|行|篇|张|部|名|排)"#) != nil
    }
    public static func needsScreen(_ command: String) -> Bool {
        position(in:command) != nil
    }
    static func position(in command: String) -> String? {
        var text = command.normalized.trimmingCharacters(in: .punctuationCharacters)
        guard text.count <= 180 else { return nil }
        // Remove only a separate, affirmative response before an ordinal.
        // Never strip an arbitrary preface or a negative instruction.
        if let cut = text.firstIndex(where:SpeechLexicon.separators.contains),
           SpeechLexicon.acknowledgement(String(text[..<cut])) {
            text = String(text[text.index(after:cut)...])
        }
        guard let m = text.captures(#"(?:ok|嗯|哦|好|好的|那|然后|现在|你|我想|请|麻烦|再|就|直接|给我|帮我|帮忙|能不能|先|[,，。]){0,10}(?:打开|点开|点击|点按|双击|选择|进入|切换到|切到|进去|点|选|访问)(?:一下)?(.+)"#)
        else { return nil }
        return isPosition(m[1]) ? m[1] : nil
    }

    /// Stop a fragment before it creates a failed trip. The next segment can
    /// complete this verb only within the same conversation.
    public static func fragment(_ input: String) -> String? {
        let s = input.normalized.trimmingCharacters(in: .punctuationCharacters)
        return s.captures(#"(?:ok|好的|好|请|那|你|现在|然后|帮我|给我|麻烦|先|去|再|[,，。]){0,8}(打开|点开|点击|搜索|搜|启动|选择|选中|切换到|移动到|移到|拖到|关闭|关掉|关上)(?:一下)?"#)?[1]
    }
    static func isIncomplete(_ input: String) -> Bool {
        let s = input.normalized.trimmingCharacters(in: .punctuationCharacters)
        if s.captures(#"(?:然后|再|帮我|请|给我|接着|你){0,6}(?:找到|找出|指出|圈出|对比|比较)(?:一下)?"#) != nil { return true }
        return fragment(input) != nil || (s.count < 64 && s.captures(#".{0,34}(?:模型|我们|我|你|这个|那个|它|他|她)(?:是不是|可以|应该|能不能|能|能否|可不可以|需要|好像|好像是)"#) != nil)
    }
}

public struct SpokenContinuation: Sendable {
    private struct Fragment: Sendable {
        let words: String
        let until: Double
    }
    private var pending: Fragment?
    private var start: (turn:Int, pending:Fragment?)?
    public init() {}
    /// A displaced conjunction can separate two commands. It carries no
    /// target of its own. Never discard an app, location or quoted phrase.
    static func transitionOnly(_ input:String) -> Bool {
        guard input.count <= 48 else { return false }
        let key = input.normalized.trimmingCharacters(in:.punctuationCharacters)
        return key.captures(#"(?:好|好的|嗯|那|现在|接着|然后|接下来|下一步|下一件事|还有|再|[，,。]){1,9}(?:呢|就是|是)?"#) != nil &&
            key.hasAny(["然后","接着","接下来","下一步","下一件事","还有"])
    }
    // Derive both halves from the same address vocabulary. Only neutral
    // forms may span a rejected fragment; never join a verb or an object.
    private static let addressCuts = SpeechLexicon.addresses.flatMap { word in
        word.indices.dropFirst().map { (String(word[..<$0]), String(word[$0...])) }
    }.sorted { $0.0.count > $1.0.count }

    static func requestPrefix(_ input: String) -> String? {
        guard input.count <= 24 else { return nil }
        let head = input.trimmed.trimmingCharacters(in:SpeechLexicon.edge)
        for (part, _) in addressCuts where head.hasSuffix(part) {
            let before = String(head.dropLast(part.count))
            if before.isEmpty || preamble(before) { return part }
        }
        return nil
    }

    static func completesRequestPrefix(_ part: String, with tail: String, gap: Int?) -> Bool {
        guard let gap, (0...250).contains(gap) else { return false }
        let next = tail.trimmed
        return addressCuts.contains { $0.0 == part && next.hasPrefix($0.1) }
    }

    /// A lead-in changes the displayed transcript, but by itself offers
    /// nothing to plan. An explicit answer to a pending question is different.
    public static func preamble(_ input:String) -> Bool {
        let key = input.normalized.trimmingCharacters(in:.punctuationCharacters)
        guard !key.isEmpty, key.count <= 48 else { return false }
        if transitionOnly(input) || SpeechEnvelope.linking(input) { return true }
        if SpeechLexicon.acknowledgement(key) ||
            (key.contains(where:SpeechLexicon.filler.contains) && afterLead(key).isEmpty) { return true }
        return key.captures(#"(?:ok|好的?|嗯|那个|那|现在|就|请|你|帮我|帮忙|给我|麻烦|能不能|可以帮我|先|然后|再|接着|接下来|还有|并且|顺便|我想|我需要|我想要|请问|[，,。]){1,12}"#) != nil
    }

    private static let actions = [
        "打开","点开","点击","查找","搜索","找到","找出","输入","选中","选择","标出","圈出","删除","发送",
        "放到","移到","拖到","切换","筛选","比较","对比","指出","定位","查看","检查"
    ]

    /// A location before the verb supplies scope, not an action. Only
    /// retain a standalone phrase, never a completed action ending in a location.
    public static func scopeOnly(_ words:String) -> Bool {
        let key = words.normalized.trimmingCharacters(in:.punctuationCharacters)
        guard key.count <= 72, key.hasAny(["在","从"]) else { return false }
        let body = afterLead(key)
        if body == "在" || body == "从" { return true }
        if body.captures(#"(?:在|从)[a-z][a-z0-9.]{1,32}"#) != nil { return true }
        guard let location = body.captures(#"(?:在|从)([^,，。；;！？!?]{1,48}?)(?:里面|里边|里头|当中|中|里|内|上面|上)(?:去|再|先|帮|帮我)?"#)?[1]
        else { return false }
        return !location.hasAny(actions)
    }

    public func hasPendingScope(turn:Int, now:Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let scope = start?.turn == turn ? start?.pending : pending, now <= scope.until else { return false }
        return Self.scopeOnly(scope.words)
    }

    /// Only an unqualified web search lead. Site, app and page-specific
    /// searches require the visual planner to select their actual field.
    public static func opensSearchField(_ input: String) -> Bool {
        let s = input.normalized.trimmingCharacters(in:.punctuationCharacters)
        return afterLead(s).captures(#"(?:(?:在)?(?:浏览器|地址栏|网址栏|全网)(?:里|里面|中)?)?(?:搜索|搜一搜|搜一下)(?:一|一下)?"#) != nil
    }

    // Strip conversational lead-ins once, only for classification. Neither
    // the utterance sent to the planner nor the literal query is rewritten.
    static func afterLead(_ text:String) -> String {
        var key = text.normalized.trimmingCharacters(in:SpeechLexicon.edge)[...]
        for _ in 0..<16 {
            if key.hasPrefix("对,") || key.hasPrefix("对，") || key.hasPrefix("对。") {
                key = key.dropFirst(2)
                continue
            }
            if let first = key.first, SpeechLexicon.filler.contains(first) {
                key = key.dropFirst()
                continue
            }
            guard let match = lead.match(key) else { break }
            key = key[match.word.endIndex...]
        }
        return String(key)
    }
    private static let leadWords = SpeechLexicon.addresses + [
        "ok","好的","好","那","你","现在","然后","接着","接下来","再",
        "先","去","就是","就","我说","我让你","能不能","呃","嗯","哦","噢","这样的话","那就",",","，","。"
    ]
    private static let lead = SpeechIndex([(true,leadWords)])
    private static let taskLead = SpeechIndex([(true, leadWords + ["声帆","现在的话","直接","顺便","赶紧","快点"])])
    private static let launchVerbs = SpeechIndex([(true, ["打开","启动","切换到","切到"])])

    // Return a slice of the original speech. Folding the whole sentence
    // here would change application names, search terms and receipt offsets.
    static func commandBody(_ text: Substring) -> Substring {
        var rest = text
        for _ in 0..<16 {
            rest = rest.drop { $0.isWhitespace || "，,。；;、".contains($0) }
            if let token = taskLead.match(rest) { rest = rest[token.word.endIndex...] }
            else if rest.prefix(2).lowercased() == "ok" { rest = rest.dropFirst(2) }
            else { break }
        }
        return rest
    }

    static func launchBody(_ raw: String) -> Substring? {
        let rest = commandBody(raw[...])
        if let verb = launchVerbs.match(rest) {
            return rest[verb.word.endIndex...].drop(while: \.isWhitespace)
        }
        guard rest.prefix(4).lowercased() == "open", rest.dropFirst(4).first?.isWhitespace == true else { return nil }
        return rest.dropFirst(4).drop(while: \.isWhitespace)
    }

    // In 把/将 constructions a final predicate completes the object.
    // Keep matching independent of SpeechSyntax (it calls this parser).
    static func objectPredicate(_ text:String) -> String? {
        let head = afterLead(text)
        guard head.first == "把" || head.first == "将", !LiveRevision.literal(text),
              !head.hasAny(["不","别","禁止","无法","取消","停止","暂停","如果","比如","假设","是否","吗","？","?",
                            "，",",","；",";","搜索","查找","改为","改成","输入"]) else { return nil }
        var body = head.dropFirst()
        while let last = body.last, "吧啦啊呀呢".contains(last) { body = body.dropLast() }
        if body.hasSuffix("了"), !body.hasSuffix("关了") { body = body.dropLast() }
        let verbs = ["圈出来","标出来","最大化","最小化","选出来","关掉","关上","关闭","关了","打开","隐藏","显示",
                     "选中","圈出","标出","标记","放大","缩小","展开","收起","整理","合并","移开","全屏",
                     "复制","静音","保存","清除","删掉","删除","清空","置顶","换掉","选上"]
        guard let verb = verbs.first(where:body.hasSuffix) else { return nil }
        let target = body.dropLast(verb.count)
        guard target.contains(where: { $0.isLetter || $0.isNumber }),
              !["都","全部","给我","一起","所有"].contains(String(target)) else { return nil }
        return verb
    }

    // A late resultative suffix can finish an already admitted predicate.
    // Require an unchanged target and a known equivalent, never arbitrary growth.
    static func finishesPredicate(_ text:String, after prefix:String) -> Bool {
        guard text.hasPrefix(prefix), text.count > prefix.count, text.count - prefix.count <= 6,
              let verb = objectPredicate(text), let stem = verb.first, prefix.last == stem,
              ["关掉","关闭","删掉","删除","选中","圈出","标出"].contains(verb),
              text.dropFirst(prefix.count).hasPrefix(verb.dropFirst()) else { return false }
        return text.dropFirst(prefix.count + verb.count - 1).allSatisfy { "吧啦啊呀呢了。！!，,".contains($0) }
    }

    // A classification of a bare verb authorizes no object. A later, directed
    // argument for this same verb can fill the slot, never start another step.
    enum Slot { case search, mark, launch }
    static func slot(_ phrase:String) -> Slot? {
        let head = afterLead(phrase)
        switch head {
        case "搜","搜索","搜索一","搜索一下","搜一搜","搜一下","查找","查找一下": return .search
        case "圈出","圈出来","圈一下","标出","标一下","标出来","框出","框出来","指出","找出","定位": return .mark
        case "打开","打开一下","启动","新开","新建","开","点开","查看","切换到": return .launch
        default: return nil
        }
    }

    // Test a single dependent clause. A leading object or direction alone
    // is not an instruction. Leave quoted payloads and compound requests alone.
    static func dependentLead(_ phrase:String) -> Bool {
        guard phrase.count <= 100, !LiveRevision.literal(phrase) else { return false }
        let head = afterLead(phrase)
        guard !head.hasAny(["，",",","。","；",";","？","?","「","“"]) else { return false }
        if head.captures(#"(?:往|向|到)(?:(?:这|那|里|外|上|下|左|右)(?:边|面|侧|头|里|儿)?)(?:去|再|帮我)?(?:搜|搜索|搜一|搜索一|搜索一下|搜一下|查找|输入|写入)?"#) != nil {
            // A direction by itself may be a complete scrolling request.
            return !["往上","往下","向上","向下","往左","往右","向左","向右"].contains(head)
        }
        if ["往","向","到"].contains(head) { return true }
        guard head.hasPrefix("把") || head.hasPrefix("将") else { return false }
        let object = String(head.dropFirst())
        if object.isEmpty || object.captures(#"(?:这|那|这些|那些|所有|所有的|全部|全部的|这个|那个|第[一二三四五六七八九十0-9]*)"#) != nil { return true }
        return ["都","全部","一起","给我","分别","统一","然后"].contains(where:object.hasSuffix)
    }

    // For an ambiguous object-first fragment wait for its predicate while
    // speech is still growing. A scored, short but valid request may settle.
    static func objectInProgress(_ phrase:String) -> Bool {
        guard phrase.count <= 80, !LiveRevision.literal(phrase) else { return false }
        let head = afterLead(phrase)
        guard head.hasPrefix("把") || head.hasPrefix("将"),
              !head.hasAny(["，",",","。","；",";","？","?","「","“"]),
              objectPredicate(phrase) == nil else { return false }
        let rest = String(head.dropFirst())
        if rest.hasAny(["进度条","音量","亮度","播放进度","播放位置","时间轴","滑杆","滑块"]),
           rest.captures(#".*(?:拉|拖|调整|调节|调|滑|移|设|设置)(?:到|成|为|至)(?:中间|一半|正中间|[0-9]{1,3}(?:[.][0-9]+)?%|[0-9]{1,5}(?:分钟|秒)|百分之[零一二三四五六七八九十百两0-9]{1,3})"#) != nil {
            return false
        }
        // Do not treat a single character inside a noun as the verb.
        if rest.hasAny(actions) || rest.hasAny(SpeechLexicon.commands) { return false }
        if rest.hasAny(["都","一起","全部","放大","缩小","全屏","最小化","最大化","置顶","合并","取消","隐藏","显示","整理"]) { return false }
        return rest.captures(#".+(?:[换关开选调改移挪放拖拉删清点标圈画切翻传读念写导发给排了吧]|一下|起来|出来|下去|过去|掉)"#) == nil
    }

    static func incompleteHead(_ phrase:String) -> Bool {
        let head = afterLead(phrase)
        if dependentLead(phrase) || objectProgress(phrase) == .missing { return true }
        let motion = head.droppingOne(["继续"]) ?? head
        if motion == "往" || motion == "向" { return true }
        if head.hasSuffix("最") || head.hasSuffix("更") {
            guard !head.hasAny(["搜索","查询","输入","写入","发送","名字","叫做","名为","「","“"]) else { return false }
            if head.hasAny(["选择","选出","选一","挑一","挑选","比较","找出","找到","圈出","标出","筛选"]) { return true }
        }
        if pendingDestination(head) { return true }
        // Leading acknowledgements and pauses cannot supply the object
        // of an imperative. Classify the stripped head, retain raw speech.
        if head.captures(#"(?:打开|启动|点开|切换到|选择|查看|搜索|搜查|查找|检索|找出|圈出|标出)(?:一下|一个|一些|新的|一个新的)?"#) != nil { return true }
        if ["一","然","接下","帮","我让","我","你","开","新","搜","查","点","点开","启动","新开","新建","选"].contains(head) { return true }
        if head.captures(#"(?:选|挑|选择|挑选|找|打开|点开|查看|切换到|点击)(?:一个|个|一条|一项|一个最|那个|这个)?(?:最+|更|新|新的|第|我的)"#) != nil { return true }
        // A trailing form of address is not a new instruction. A completed
        // first clause is still available to the independent prefix path.
        if head.hasAny(["，",","]), head.captures(#".+[,，](?:然后|那|那就|接着|再|还有)?(?:你|帮我|请你|你帮我|你选|你选择|打开|点开|找|选)"#) != nil { return true }
        if head.captures(#"(?:打开|开|启动|新开|新建|创建|选择|查看|找|选|搜索|查找)(?:一|一下|一个|个|新的|一个新的|一个新|第[一二三四五六七八九十0-9]*)"#) != nil { return true }
        return slot(phrase).map { $0 != .mark } ?? false
    }

    enum ObjectProgress { case complete, missing, qualifying }

    /// Live may emit a demonstrative, a classifier and the noun as
    /// separate updates. Wait only on the dependent object, never on
    /// an independent clause or a literal supplied for search or entry.
    static func objectProgress(_ words:String) -> ObjectProgress {
        guard (3...180).contains(words.count), words.hasAny(["的那","的这","的 那","的 这",",","，"]),
              !words.hasAny(["搜索","搜一下","查找","查询","输入","写入","发送","叫做","名为","「","“","?","？"]),
              !LiveRevision.literal(words) else { return .complete }
        let text = words.normalized.trimmingCharacters(in:SpeechLexicon.edge)
        if let split = text.lastIndex(where: { $0 == "," || $0 == "，" }),
           ["那","这","再","接着","然后","还有","并且"].contains(String(text[text.index(after:split)...])) {
            return .missing
        }
        guard let pivot = text.lastIndex(of:"的"), text[..<pivot].count >= 2 else { return .complete }
        let tail = String(text[text.index(after:pivot)...])
        if tail == "那" || tail == "这" || tail == "那一" || tail == "这一" { return .missing }
        guard tail.count <= 5,
              let group = tail.captures(#"[那这]一?[个项条张份款本段家种]([\p{Han}]{0,2})"#),
              !group[1].hasAny(["开","关","选","点","删","发","搜","改","吧","啊","呀","呢","吗","了"]) else { return .complete }
        return .qualifying
    }

    /// "选出最高的条目，最…" can still be refining the same object.
    /// Keep the first complete clause eligible. Do not replace its worker
    /// for just an adjective fragment. A real pause can close the phrase.
    static func growingRefinement(_ phrase:String) -> Bool {
        if objectProgress(phrase) == .qualifying || describesPriorNoun(phrase) { return true }
        guard (6...200).contains(phrase.count), phrase.hasAny(["最","更"]),
              !phrase.hasAny(["搜索","发送","输入","写入","叫做","「","“","?","？"]),
              !LiveRevision.literal(phrase) else { return false }
        let key = afterLead(phrase)
        guard let last = key.lastIndex(where: { $0 == "最" || $0 == "更" }),
              key[last...].count <= 3, key.last != "的",
              let first = key.firstIndex(where: { $0 == "最" || $0 == "更" }),
              first < last, key[first..<last].count > 3, key[first..<last].contains("的"),
              String(key[..<first]).hasAny(["选","挑","找","圈","比较","标出","筛选"]),
              !String(key[first..<last]).hasAny(["接着","然后","另外","并且","再帮","再选","再找"])
        else { return false }
        return true
    }

    /// An explanatory clause can start with only a pronoun, a location
    /// or a repeat of a noun just mentioned. It contributes context, not
    /// another requested step. A fresh verb or a new noun ends this rule.
    static func describesPriorNoun(_ phrase:String) -> Bool {
        guard (4...240).contains(phrase.count),
              let split = phrase.lastIndex(where: { $0 == "," || $0 == "，" }),
              !phrase.hasAny(["搜","查询","查找","发送","输入","写入","名字","叫做","「","“","?","？","不要","别"]),
              !LiveRevision.literal(phrase) else { return false }
        let before = String(phrase[..<split]).normalized
        let extra = String(phrase[phrase.index(after:split)...]).normalized
        guard before.count >= 2, !extra.isEmpty, extra.count <= 48,
              let parts = extra.captures(#"(?:就是)?(?:它|他|她|那里|这里|上面|下面|里面|这边|那边)(?:那边|那里|这里|上面|里面|下面)?(?:不是|应该|好像)?(?:有|是|还有)?(?:[一这那]?[个项条张份种])?([\p{Han}a-z0-9]{0,28})"#)
        else { return false }
        let noun = parts[1]
        if noun.isEmpty { return true }
        guard !noun.hasAny(actions), !noun.hasAny(["关","别","停","不","再","换","改","要","取","点","去","和","先","给","帮","把","请","然后"]) else { return false }
        return before.contains(noun)
    }

    // A complete first step can already be in flight when a second
    // constituent starts arriving. Avoid replanning against half a target.
    private static func pendingDestination(_ text:String) -> Bool {
        guard text.count <= 240, !text.isEmpty,
              let tail = text.split(whereSeparator: { "，,。;；".contains($0) }).last else { return false }
        let clause = String(tail)
        if ["拉到","调到","拖到","移动到","移到","切换到","拖至","拉至","调至","改为","调成","设置成",
            "设置为","换成","切换成","拖动到","拖拽到","改成"].contains(where:clause.hasSuffix) {
            // A literal query can end with the name of a command.
            return !clause.hasAny(["搜索","查找","输入","发送","名字","叫做","名为","「","“"])
        }
        guard let object = clause.captures(#"(?:然后|再|你|帮我|我说|请){0,5}(?:把|将)(?:那个|这个|当前的)?([^，,。!?？]{0,50})"#)?[1] else { return false }
        // Admit an unfamiliar predicate normally. Only known noun endings
        // and dangling conjunctions are safely identifiable as incomplete.
        return object.isEmpty || ["也","给","给我","的","先","到","成","那个","这个","第","快速","进度",
               "按钮","开关","模式","进度条","滑块","窗口","标签页","应用","菜单","输入框","选项","链接",
               "标记","文件","表格","页面","文档","图片","视频","工具栏","窗口里"].contains(where:object.hasSuffix)
               && !object.hasAny(["打开","关闭","关掉","删","移动","拖","拉","设为","调整","最小化","放大","缩小",
                                 "复制","保存","改成","设置","切换","选择","置顶","放在","换成","清空","选中","发送"])
    }

    // Resolving an omitted object requires a current selection task and a
    // separate positive verdict. This never applies to a standalone "打开".
    package static func usesSelection(_ phrase:String) -> Bool {
        if RequestContinuity.selectionModifier(phrase) || RequestContinuity.refersToSelection(phrase) { return true }
        guard !phrase.hasAny(["?","？","如果","比如","不要","不想","能不能","别","刚才","还是"]) else { return false }
        return afterLead(phrase).captures(#"(?:打开|点开|查看|选中|选它)(?:一下)?(?:吧|呀|啊|嘛)?"#) != nil
    }
    package static func suppliesSelection(_ goal:String) -> Bool {
        let text = RequestContinuity.latest(goal)
        guard !text.isEmpty, !Boundary.sensitive(text), !LiveRevision.literal(text),
              !LocalIntent.isAsideOrRefusal(text) else { return false }
        if RequestContinuity.comparisonFollowUp(text,after:goal) || ViewRequirement.standaloneComparison(text) { return true }
        // A qualification ("the least expensive one") refines a selection;
        // a different action in the latest clause ends that association.
        if qualifiesSelection(text) {
            let clauses = goal.components(separatedBy:LiveRevision.additionSeparator)
            if let head = clauses.dropLast().reversed().prefix(4).first(where:{ !qualifiesSelection($0) }) {
                return suppliesSelection(head)
            }
        }
        return ScreenReference.requestsAnnotation(text) ||
            text.hasAny(["挑选","挑一","选出","找出","选中","选一个","选个","选取","推荐一个","选择"])
    }

    static func qualifiesSelection(_ phrase:String) -> Bool {
        let key = afterLead(phrase)
        guard key.count <= 42, !SpeechLexicon.command.begins(key),
              !key.hasAny(["吗","呢","?","？","，",",","还是","或者","如果","比如","假如","不要","先别"]),
              !key.hasSuffix("最"), !key.hasSuffix("更") else { return false }
        return key.captures(#"(?:那个|这个|要|挑|选)?(?:最+|比较|更)[^。;；]{2,32}"#) != nil
    }

    // A menu/setting name can temporarily be scored as background while
    // the speaker is still forming the predicate. It is NOT an instruction.
    static func possibleSetting(_ text:String) -> Bool {
        let name = afterLead(text)
        guard (2...24).contains(name.count), name.allSatisfy({ $0.isLetter || $0.isNumber }),
              !Boundary.sensitive(name), SpeechAct(text) == .request,
              !name.hasAny(SpeechLexicon.commands), !name.hasAny(SpeechLexicon.brakes),
              !name.hasAny(["关","调","设为","改为","如果","比如","他们","已经","我说","不要","不想","不行","别","没"]) else { return false }
        return true
    }
    static func beginsAdjustment(_ text:String) -> Bool {
        let s = text.normalized.trimmingCharacters(in:SpeechLexicon.edge)
        return ["开","关","改","设","调","换","切","降","升","选","拉","增","减","放","缩"].contains(where:s.hasPrefix)
    }

    static func waitingForSearch(_ words: String) -> Bool {
        // Live may judge a leading connector or half of the search verb
        // actionable. Neither has a target yet. Keep the browser receipt.
        let clause = words.normalized.trimmingCharacters(in: .punctuationCharacters)
        return clause.captures(#"(?:然后再?|接下来|接着|之后|并且|再|顺便)(?:你|请|帮我|给我){0,3}(?:搜索一|搜一)?"#) != nil ||
            clause.captures(#"(?:请|帮我|给我){0,3}(?:搜索一|搜一)"#) != nil ||
            ["搜","搜索"].contains(ScreenReference.fragment(words) ?? "")
    }
    /// An imperative ending with a bare classifier is often immediately
    /// followed by the selection criteria. Skip only speculative work on
    /// this fragment. A real admission can still mean "pick any one".
    package static func previewMissingQualifier(_ phrase:String) -> Bool {
        guard phrase.count <= 110, !phrase.contains(where:\.isNewline),
              !phrase.hasAny(["随便","任意","随机","随意","随手","任一","哪个都","任选","。","！","!"]),
              !LiveRevision.literal(phrase) else { return false }
        let key = afterLead(phrase)
        return key.captures(#"(?:挑选|挑出|选出|推荐|圈出|标出|选取|挑|选|找出|找)(?:一下)?(?:一|两)?[个条项张款份部种本段]"#) != nil
    }
    // A pause ends the short utterance, not the unfinished request. Keep
    // its exact spelling, including a destination or qualifier before a verb.
    static func needsObject(_ words: String) -> Bool {
        // An ordinal followed by an unfinished relative clause has no
        // stable target. Do not plan the verb embedded in the modifier.
        if words.count <= 96, words.contains("第"),
           afterLead(words).captures(#"(?:打开|点开|点击|点按|选中|选择|进入|切到|切换到|双击|访问|点|选)(?:一下)?(?:倒数)?第(?:[零〇一二两三四五六七八九十百千\d]{1,6}(?:个|条|项|行|篇|张|列|款|部|名|排)(?:搜(?:索)?(?:出(?:来)?|到)?|找(?:到)?|筛(?:选)?(?:出(?:来)?)?|列(?:出(?:来)?)?)(?:的(?:结)?)?)?"#) != nil {
            return true
        }
        let key = words.normalized.trimmingCharacters(in:.punctuationCharacters)
        guard !key.isEmpty, key.count < 240, !Boundary.sensitive(words),
              !LiveRevision.literal(words), !LocalIntent.isAsideOrRefusal(words),
              ConversationCue.recognize(words) == nil else { return false }
        if ScreenReference.isIncomplete(words) || waitingForSearch(words) || incompleteHead(words) || scopeOnly(words) { return true }
        // A classifier or a numeric prefix cannot close a comparison or
        // an adjustment. Only its own complete spelling may be admitted.
        if !key.hasAny(["搜索","查询","输入","填写","写入","发送"]),
           key.hasAny(["认为","觉得","这一页","圈出","选出","比较","对比","告诉我","结果里"]),
           ["哪","哪一","哪个的","哪一个的","哪个播放","哪一个播放","的播放","量是最"].contains(where:key.hasSuffix) {
            return true
        }
        if key.hasAny(["进度条","音量","亮度","播放进度","播放位置","时间轴","滑杆","滑块"]),
           !key.hasAny(["搜索","输入","查找","查看"]),
           words.normalized.trimmingCharacters(in:SpeechLexicon.edge).captures(#".*(?:拉|拖|调整|调节|调|滑|移|设|设置)(?:到|成|为|至)(?:百分之?|[零一二三四五六七八九十百两0-9.:]{0,12})"#) != nil { return true }
        if key.captures(#"(?:然后|请|再|帮我|你|给我|接着|[,，]){0,8}(?:看|看看|看一下|查一下|确认一下|检查一下|帮我找|找|帮我把|把|帮我在|帮我)"#) != nil { return true }
        if ["会不会","是否","有没有","能否","是不是","能不能","可不可以"].contains(where:key.hasSuffix) { return true }
        // A complete first step followed by an unfinished second one
        // must not be swallowed as a long location before the last verb.
        guard let match = key.captures(#"(?:然后|接着|请|帮我|你|再|给我|先|[,，]){0,8}(?:(?:在|到|从)(.{1,45}))?(?:搜索|查找|找到|找出|比较|对比|圈出|标出|指出|筛选|定位|选中|切换到|打开|选择|点击|查看)(?:一下)?"#) else { return false }
        return !match[1].hasAny(actions)
    }

    static func joined(_ prefix:String, _ raw:String) -> String? {
        let words = raw.trimmed
        let key = words.normalized.trimmingCharacters(in:.punctuationCharacters)
        guard !key.isEmpty, words.count + prefix.count <= 1600, !words.hasPrefix(prefix),
              SpeechAct(words) == .request, !LiveRevision.isCorrection(words), !Boundary.sensitive(words),
              !LiveRevision.literal(words), !words.hasAny(["先别","不要","取消","暂停","停止"])
        else { return nil }
        // A fresh imperative after a pause starts its own turn. A bare
        // connective must not make a stale verb its object ("关掉再关").
        if key == "再" || key == "又" || key == "另外" || key == "还要" { return nil }
        if dependentLead(prefix), afterLead(words).hasPrefix("把") || afterLead(words).hasPrefix("将") { return nil }
        if scopeOnly(prefix),
           key.captures(#"(?:请|你|帮我|再|先|去){0,4}(?:搜|查|找|看|筛选|定位|选中|选择|标出|圈出|指出|对比|比较|检查|显示|列出).*"#) != nil {
            return prefix + words
        }
        guard key.captures(#"(?:ok|好|那|请|你|先|麻烦|再|现在|给我){0,8}(?:打开|搜索|搜一下|启动|切换|发送|删除|输入|点击|点开|帮我|然后|接着|换个|关闭|关掉|再关|看一下|查一下|找到|圈出|对比|比较|选择|查看|确认|同意|继续|返回|不用|别|不对).*"#) == nil
        else { return nil }
        if key.hasPrefix("看"), prefix.normalized.hasSuffix("看") { return nil }
        return prefix + words
    }

    public mutating func consume(_ raw: String, turn:Int? = nil, now: Double = ProcessInfo.processInfo.systemUptime,
                                 hasSelection:Bool = false) -> String? {
        // Revisions replace a burst. Always replay from the same boundary.
        if let turn {
            if let start, start.turn == turn { pending = start.pending }
            else { start = (turn,pending) }
        } else { start = nil }
        var words = raw.trimmed
        if hasSelection && Self.usesSelection(words) {
            pending = nil
            return words
        }
        if let prefix = pending, now <= prefix.until, let joined = Self.joined(prefix.words, words) {
            words = joined
        }
        pending = nil
        if Self.needsObject(words) {
            pending = Fragment(words:words,until:now + (ScreenReference.fragment(words) == nil ? 4 : 8))
            return nil
        }
        if Self.waitingForSearch(words) || ScreenReference.isIncomplete(words) { return nil }
        return words
    }
}
