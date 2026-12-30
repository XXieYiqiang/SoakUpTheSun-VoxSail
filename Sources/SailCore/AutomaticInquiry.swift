import Foundation

/// Compatibility with older JSON planners and delayed tool results.
/// The caller selects this behavior from the actual drive mode.
enum AutomaticInquiry {
    /// Conservative evidence for a *retry*, never an executable instruction.
    /// A screen question, literal, status report or option must remain a reply.
    static func expectsAction(_ goal:String) -> Bool {
        let words = RequestContinuity.latest(goal)
        guard (2...420).contains(words.count), !LiveRevision.literal(words),
              !explicitlyRequested(in:words), !LocalIntent.isAsideOrRefusal(words),
              !words.hasAny(["?","？","怎么","如何","什么","是否","吗","如果","假如","别","不要","不用","已经","举个","比如","或者","还是"]),
              !Boundary.sensitive(words) else { return false }
        let key = SpokenContinuation.afterLead(words)
        guard !SpokenContinuation.incompleteHead(key) else { return false }
        return key.captures(#"(?:点击|点开|点一下|打开|启动|切换到|切到|选择|选中|选一个|挑一个|拖动|拖到|滚动|往下滚|往上滚|翻到|搜索|查找|新建|放大|缩小|聚焦|勾选|取消勾选).{1,320}"#) != nil
    }

    static func promisesOnly(_ item:PlanItem) -> Bool {
        guard case .answer(let reply) = item.action, item.replyPin == nil, !item.isFinding,
              (3...96).contains(reply.count),
              !reply.hasAny(["？","?","无法","不能","没有","没找到","未能","失败","需要","已经","已在","已打","已选","刚才","完成","权限","不可用","请先","不到","如果","但是","不过","首先","目前","结果是","发现","显示","必须","「","“","”","：",":"]) else { return false }
        let key = reply.normalized.trimmingCharacters(in:SpeechLexicon.edge)
        return key.captures(#"(?:(?:好(?:的)?|行|收到|明白(?:了)?|可以)[，,。!！]?)?(?:我(?:现在|这就|马上|会|将|来|正在)|我帮你|正在|马上|现在就|这就)(?:帮你|为你|帮您|为您|来|先|去|马上|直接){0,3}(?:点击|点开|打开|启动|切换|选择|选中|选|挑|拖动|滚动|翻到|搜索|查找|新建|放大|缩小|聚焦|勾选)[^，,。；;！!]{0,68}"#) != nil
    }

    /// A recommendation is a useful answer to a question. When explicitly
    /// asked to operate a selection control, it can only justify re-reading
    /// the screen. Never derive a button name or click from model prose.
    static func suggestionOnly(_ item:PlanItem, for goal:String) -> Bool {
        guard case .answer(let text) = item.action, !item.isFinding, item.replyPin == nil,
              (4...96).contains(text.count),
              !text.hasAny(["已经","已选","当前","正在","没有","找不到","无法","不能","不可","暂时","失败","权限","需要","只能","请先","？","?"]),
              !text.contains(where:\.isNewline),
              !goal.hasAny(["告诉我","建议","推荐","说一下","分析","只看","不要","不用","如何","为什么","问一下"]),
              expectsAction(goal) else { return false }
        let verb = SpokenContinuation.afterLead(RequestContinuity.latest(goal))
        guard verb.captures(#"(?:点击|点开|选择|选中|选一个|勾选)[^？?]{1,96}"#) != nil else { return false }
        return text.trimmed.captures(#"(?:我(?:更)?)?(?:建议|推荐)(?:你|您)?(?:直接|可以|优先)?(?:选择|选中|选|点击|点开|勾选)[^，,。；;！？!?]{1,64}[。！!]?"#) != nil
    }

    // The operator can deliberately make an interview or a manual step
    // part of the task. A model's question never opts the operator in.
    static func explicitlyRequested(in goal: String) -> Bool {
        let words = RequestContinuity.latest(goal)
        let key = words.normalized
        guard key.hasAny(["先问我","前问我","等我","askmefirst","waitforme"]),
              !key.hasAny(["不用","不需要","别问","不要","别等","无需","不必","dont","don't","don’t"]),
              !LiveRevision.literal(words), !LocalIntent.isAsideOrRefusal(words) else { return false }
        return true
    }

    static func requested(by item: PlanItem) -> Bool {
        switch item.action {
        case .ask, .verifyIntent, .handoff:
            return true
        case .answer(let text) where item.replyPin == nil:
            // A normal answer may quote a question. Only intercept a
            // request for input addressed back to the operator.
            let reply = text.trimmed
            return (reply.hasSuffix("？") || reply.hasSuffix("?")) &&
                reply.hasAny(["你是","您是","你想","您想","你要","您要","您说的","你说的","是否","需要我",
                              "要我","可以吗","要继续","确认","请问","请告诉","do you want","shall i","should i"])
        default: return false
        }
    }
}
