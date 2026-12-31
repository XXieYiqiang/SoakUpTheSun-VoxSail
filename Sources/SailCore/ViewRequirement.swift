import Foundation

/// A requested observation stays tied to its source set. A request to find
/// an extreme never implicitly grants permission to change that set.
struct ViewRequirement: Sendable, Equatable {
    enum Scope: Equatable, Sendable { case visible, list, sort(String), openMarked }
    let words: String
    let mark: Bool
    let scope: Scope
    let comparison: Bool
    var needsSortLabel: Bool {
        if case .sort = scope { return true }
        return false
    }
    var singleScreen: Bool { scope == .visible }
    private static let ranks = ["最多","最少","最高","最低","最贵","最便宜","最大","最小","最短","最长","最早","最晚","最新","最热","最冷","最受欢迎","排名第一","排第一","第二高","第二低","第几名","最高分","比较","对比","哪个更","highest","lowest","largest","cheapest","mostviewed"]
    private static let listScopes = ["整页","整个页面","整个列表","所有页内","滚动查找","往下翻","全部结果","翻到底"]
    private static let scrolling = ["滚动","翻页"]
    private static let otherNavigation = ["点击","进入","打开","点开","跳转","输入","发送","搜索","搜一下","搜一搜","关闭","切换","切到","改成","排序为","拖动","拉到","下载","删除","播放一下"]
    private static let navigation = otherNavigation + scrolling
    private static let requests = ["哪","找出","找到","看看","选出","指出","请问","帮我看","告诉我","比较","对比","识别","列出","排序里","这一页","当前页","屏幕上","当前位置","可见","这一屏","列表中","这些","这里","which","showme"]
    // A complete visible comparison can be referenced by a following
    // annotation. Never import a prior navigation step or a quoted value.
    static func readOnlyComparison(_ text:String) -> Bool {
        let syntax = SpeechSyntax(text)
        guard !syntax.negative, !syntax.reported, !syntax.replacement, !syntax.literal,
              syntax.brake == nil, !syntax.hasFollowup, !syntax.incompleteQuote,
              !text.hasAny(navigation), !LocalIntent.isAsideOrRefusal(text),
              let request = Self(text), request.singleScreen, request.comparison, !request.mark
        else { return false }
        return true
    }

    static func standaloneComparison(_ text:String) -> Bool {
        guard text.count <= 128, !text.hasAny(navigation + SpeechLexicon.brakes),
              !text.hasAny(["不","别","如果","假如","假设","举例","比如","例如","或者","还是","举个","仅供"]),
              !LiveRevision.literal(text), !LocalIntent.isAsideOrRefusal(text),
              let view = ViewRequirement(text), view.singleScreen, view.comparison, !view.mark else { return false }
        let question = SpokenContinuation.afterLead(text)
        return question.captures(#"(?:看看|看一下|找出|选出|找一下|比较|对比|告诉我|查看)?(?:哪一?[个项条家款部行种]|谁|什么)[\p{Han}a-z0-9]{0,18}(?:最|更)(?:高|低|大|小|多|少|长|短|早|晚|贵|便宜)(?:的|呢|啊)?(?:[,，]?在?(?:这|这一|当前|本)?(?:页|屏|页面|屏幕|列表)(?:里面|上|中|内|里)?)?"#) != nil
    }

    // The question opener may have been classified as an incomplete
    // utterance. A metric and its ordering are data, not authorization.
    // Only carry a single, fully parsed field, never a free-form prefix.
    static func annotationSubject(_ text:String) -> String? {
        if standaloneComparison(text) { return text }
        guard text.count <= 96, !LiveRevision.literal(text), !Boundary.sensitive(text),
              let order = MetricOrder(text), order.rank == 1 else { return nil }
        let key = SpokenContinuation.afterLead(text)
        let fields = order.field.labels.filter { $0.count > 1 }
            .map { NSRegularExpression.escapedPattern(for:$0) }.joined(separator:"|")
        // A cut can fall anywhere inside the question opener. Keep
        // only a metric, order and scope. Do not infer a missing metric.
        guard !key.hasAny(navigation + SpeechLexicon.brakes),
              !key.hasAny(["不","别","如果","假如","假设","例如","比如","举例","或者","还是","除了","他说","她说","叫他"]) else { return nil }
        let prefix = #"(?:看一下|看看|一下|看|下|找出|选出|找一下|查看|告诉我|指出|出)?[,]?(?:哪?一?[个项条款家种部行]|谁)?(?:视频|产品|商品|选项|条目)?的?[,]?"#
        let ranking = #"(?:是|为)?最(?:高|低|多|少|大|小|早|新|长|短|便宜|贵)的?(?:呢|啊|呀)?"#
        let scope = #"(?:[,]?在?(?:这一?个?|当前|本)?(?:页|屏|页面|屏幕|列表)(?:里面|里边|上面|上|中|内|里)?)?"#
        let pattern = prefix + "((?:" + fields + ")" + ranking + scope + ")"
        return key.captures(pattern)?[1]
    }

    private static func requestedSort(_ text: String) -> String? {
        guard !text.hasAny(["不要","不许","别","没让","不准","不用","禁止","不切"]) else { return nil }
        return text.captures(#".*?(?:切换到|切到|改成|点击|点一下|按)(.{1,18}?)(?:排序|排列|然后|再圈|之后|再找|,|，).*"#)?[1]
    }
    /// A Live scan grants movement within the current list only. The
    /// planner determines the metric, coverage and whether to annotate.
    init(scan goal:String) {
        words = goal
        scope = .list
        comparison = true
        mark = false
    }

    init?(_ goal:String) {
        guard !goal.isEmpty, goal.utf8.count < 32_768, !Boundary.sensitive(goal) else { return nil }
        let parts = goal.replacingOccurrences(of:"\n补充意见 ",with:LiveRevision.additionSeparator)
            .components(separatedBy:LiveRevision.additionSeparator)
        var active = "", draw = false, rank = false, limit = Scope.visible
        for part in parts where !part.trimmed.isEmpty {
            let key = part.normalized.trimmingCharacters(in:SpeechLexicon.edge)
            if PlanningFocus.urgency(part) || SpokenContinuation.preamble(part) { continue }
            if LiveRevision.literal(part) { active = ""; draw = false; rank = false; continue }
            let follow = !active.isEmpty && RequestContinuity.comparisonFollowUp(part, after:active)
            let graphical = ScreenReference.requestsAnnotation(part)
            let ranked = key.hasAny(Self.ranks) && (key.hasAny(Self.requests) || graphical || follow)
            let stopMark = key.hasAny(["别圈","不要圈","不用圈","取消标注","不要标","不用标","只回答"])
            let sort = Self.requestedSort(key)
            let explicitOrder = key.range(of:#"(?:先|然后|接着|再)?(?:打开|进入|搜索|搜一下|输入|点开|启动|访问).+?(?:然后|之后|接着|再帮|再圈|并圈|并标|再找|再看)"#,options:.regularExpression) != nil
            if explicitOrder || (key.hasAny(["搜索","搜一下","输入","写入"]) && !key.hasAny(["搜索结果","搜索页","搜索列表"]) && !graphical) {
                active = ""; draw = false; rank = false; continue
            }
            let nextInput = key.hasAny(Self.navigation) && !key.hasAny(["没让","不要","不是","不许","别点","不点","不改","不切","不用","搜索结果","搜索页"])
            let correction = ranked && rank && key.hasAny(["没让","不是","不对","我是说","排序里","排序中","我的意思","改成","换成"])
            let linking = (follow || correction || stopMark || (graphical && !ranked && !nextInput)) && !active.isEmpty
            if !graphical && !ranked && !(linking && !nextInput) {
                active = ""; draw = false; rank = false; continue
            }
            // Scrolling can be the means of observing a requested list.
            // It grants no authority to follow unrelated navigation verbs.
            let list = key.hasAny(Self.listScopes)
            let scansList = list && ranked && !key.hasAny(Self.otherNavigation)
            if nextInput && !scansList && !graphical && sort == nil && !follow {
                active = ""; draw = false; rank = false; continue
            }
            if !linking { draw = false; rank = false; limit = .visible; active = "" }
            draw = !stopMark && (draw || graphical)
            rank = rank || ranked
            active = active.isEmpty ? part : active + LiveRevision.additionSeparator + part
            if let sort { limit = .sort(sort) }
            else if list { limit = .list }
            else if key.hasAny(["当前","可见","这一屏","这一页","排序里","不要动","不滚动","这页"]) { limit = .visible }
            if draw && key.hasAny(["再打开","然后打开","再点开","之后打开","然后点开","再点击"]) {
                limit = .openMarked
            }
        }
        guard !active.isEmpty && (draw || rank) else { return nil }
        words = active; mark = draw; scope = limit; comparison = rank
    }
    func allows(_ item:PlanItem, scene:Snapshot, sorted:Bool, marked:Patch?) -> Bool {
        if !item.action.changesDesktop { return true }
        switch (scope,item.action) {
        case (.list,.scroll): return true
        case (.sort(let name),.click(let point,.single)) where !sorted:
            guard let word = scene.controlWord(at:point), !word.requiresReview else { return false }
            let label = word.text.normalized
            return label == name || label == name + "排序"
        case (.openMarked,.click(let point,.single)): return marked?.contains(point) == true
        default: return false
        }
    }
    var instruction:String {
        var line = "只依据用户指定的范围，保留原始列表和顺序。"
        switch scope {
        case .visible: line += "只检查当前可见项，禁止滚动、导航、点击或切换排序。"
        case .list: line += "只有核对完整列表时可在原列表滚动，逐项去重，不可改变排序或打开详情。已确认的滚动不能重发。核对首尾及中间内容后才能报告整页排名，范围不全时只报告已核对部分，说明缺失范围。"
        case .sort: line += "只允许选择指定排序一次，核实选中状态与列表更新后比较。"
        case .openMarked: line += "先标注，核实仍是原对象后才可打开它。"
        }
        if comparison {
            line += "按卡片或行列核对指标、图标、单位与数值。不要把其他指标、日期或时长混入。说明实际覆盖范围和并列项。"
            if singleScreen {
                line += "检查画面四边的候选。边缘项目只要指标和归属完整可辨就参与比较，标出可见的指标区域，不推测屏外坐标。"
            }
        }
        if mark { line += "必须交付可见图形，不在旁边附加说明文字。无法确认时说明缺失的证据。" }
        return line
    }
}

extension Trip {
    var viewRule:ViewRequirement? {
        if let voiceView {
            return voiceView == .list ? ViewRequirement(scan:goal) : nil
        }
        if let restriction = resumedComparison { return restriction }
        // An explicit navigation prefix loses ownership when it has a
        // page receipt. Do not let a later clause repeat that operation.
        if let prior = speechCoverage.observedNavigation, goal.hasPrefix(prior), goal.count > prior.count {
            return ViewRequirement(String(goal.dropFirst(prior.count))) ?? requestedView
        }
        return requestedView
    }
}
