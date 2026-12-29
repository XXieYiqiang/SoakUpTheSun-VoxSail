import Foundation

/// An ordinal describes a position on the user's current page. It cannot
/// identify an installed application, even if its spelling matches one.
public enum ScreenReference {
    static func isPosition(_ value: String) -> Bool {
        let noun = value.normalized.trimmingCharacters(in: .punctuationCharacters)
        return noun.captures(#"(?:列表中|列表里|上面|下面|页面上|搜索到|搜到|结果里|结果中|这里|里面|其中|最上面|最下面|左边|右边|当前页|刚才|刚才那个|的|在|显示|搜索结果|一下){0,6}(?:(?:倒数)?第[零〇一二两三四五六七八九十百千\d]{1,6}|最前|最后|首|头|上|下|这|那|最上面|最下面|左边|右边)(?:一)?(?:个|条|项|行|篇|张|列|页|款|位|部|幅|段|支|名|排)(?:的)?(?:结果|搜索结果|视频|链接|网页|页面|网站|选项|文件|文件夹|按钮|应用|图片|标签|标签页|商品|窗口|文档|帖子|新闻|文章|卡片|项目|图标|网址|软件|匹配项|内容|记录)?(?:吧|呀|啊|试试|看看)?"#) != nil
            || noun.captures(#"(?:搜索结果|链接|网页|结果|标签页|应用|选项|视频|文件|文件夹)?(?:倒数)?第[一二两三四五六七八九十百\d]{1,5}(?:个|项|条|行|页|名)?(?:吧|呀|啊)?"#) != nil
    }
    public static func needsScreen(_ command: String) -> Bool {
        position(in:command) != nil
    }
    static func position(in command: String) -> String? {
        position(inNormalized: command.normalized)
    }
    static func position(inNormalized command: String) -> String? {
        let text = command.trimmingCharacters(in: .punctuationCharacters)
        guard text.count <= 180,
              let m = text.captures(#"(?:ok|好|那|然后|现在|你|我想|请|麻烦|再|就|直接|给我|帮我|帮忙|能不能|先|[,，。]){0,10}(?:打开|点开|点击|点按|双击|选择|进入|切换到|切到|进去|点|选|访问)(?:一下)?(.+)"#)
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
    /// A lead-in changes the displayed transcript, but by itself offers
    /// nothing to plan. An explicit answer to a pending question is different.
    public static func preamble(_ input:String) -> Bool {
        let key = input.normalized.trimmingCharacters(in:.punctuationCharacters)
        guard !key.isEmpty, key.count <= 48 else { return false }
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
        guard key.count <= 72, key.hasAny(["在","从"]),
              let location = key.captures(#"(?:ok|好|现在|请|然后|接着|接下来|再|就|你|帮我|给我|先|[,，]){0,8}(?:在|从)([^,，。；;！？!?]{1,48}?)(?:里面|里边|里头|当中|中|里|内|上面|上)(?:去|再|先|帮我)?"#)?[1]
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
        return s.captures(#"(?:ok|好的?|请|那|你|现在|然后|接着|再|帮我|给我|麻烦|先|去|[,，。]){0,10}(?:搜索|搜一搜|搜一下)(?:一|一下)?"#) != nil
    }

    static func waitingForSearch(_ words: String) -> Bool {
        // Live may judge a leading connector or half of the search verb
        // actionable. Neither has a target yet. Keep the browser receipt.
        let clause = words.normalized.trimmingCharacters(in: .punctuationCharacters)
        return clause.captures(#"(?:然后再?|接下来|接着|之后|并且|再|顺便)(?:你|请|帮我|给我){0,3}(?:搜索一|搜一)?"#) != nil ||
            clause.captures(#"(?:请|帮我|给我){0,3}(?:搜索一|搜一)"#) != nil ||
            ["搜","搜索"].contains(ScreenReference.fragment(words) ?? "")
    }
    // A pause ends the short utterance, not the unfinished request. Keep
    // its exact spelling, including a destination or qualifier before a verb.
    static func needsObject(_ words: String) -> Bool {
        let key = words.normalized.trimmingCharacters(in:.punctuationCharacters)
        guard !key.isEmpty, key.count < 240, !Boundary.sensitive(words),
              !LiveRevision.literal(words), !LocalIntent.isAsideOrRefusal(words),
              ConversationCue.recognize(words) == nil else { return false }
        if ScreenReference.isIncomplete(words) || waitingForSearch(words) || opensSearchField(words) || scopeOnly(words) { return true }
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
        if scopeOnly(prefix),
           key.captures(#"(?:请|你|帮我|再|先|去){0,4}(?:搜|查|找|看|筛选|定位|选中|选择|标出|圈出|指出|对比|比较|检查|显示|列出).*"#) != nil {
            return prefix + words
        }
        guard key.captures(#"(?:ok|好|那|请|你|先|麻烦|再|现在|给我){0,8}(?:打开|搜索|搜一下|启动|切换|发送|删除|输入|点击|点开|帮我|然后|接着|换个|关闭|看一下|查一下|找到|圈出|对比|比较|选择|查看|确认|同意|继续|返回|不用|别|不对).*"#) == nil
        else { return nil }
        if key.hasPrefix("看"), prefix.normalized.hasSuffix("看") { return nil }
        return prefix + words
    }

    public mutating func consume(_ raw: String, turn:Int? = nil, now: Double = ProcessInfo.processInfo.systemUptime) -> String? {
        // Revisions replace a burst. Always replay from the same boundary.
        if let turn {
            if let start, start.turn == turn { pending = start.pending }
            else { start = (turn,pending) }
        } else { start = nil }
        var words = raw.trimmed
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
