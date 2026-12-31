import Foundation

/// Only changes the planner's view. Speech admission, dispatch ownership,
/// task identity and the journal continue to use the full original spelling.
enum PlanningFocus {
    private static let split = LiveRevision.additionSeparator

    static func urgency(_ words:String) -> Bool {
        let body = words.normalized.trimmingCharacters(in:SpeechLexicon.edge)
        return body.captures(#"(?:你|请|麻烦)?(?:再|稍微)?(?:快点|快一点|赶紧|快些|抓紧)+(?:啊|呀|吧)?"#) != nil
    }

    // Only whole status questions about the pending work are reminders.
    // An unfinished lead is held during speech and re-evaluated on quiet.
    static func progress(_ words:String, goal:String) -> BrowserClause.Echo {
        let body = words.normalized.trimmingCharacters(in:SpeechLexicon.edge)
        guard !body.isEmpty, body.count <= 96, !LiveRevision.literal(goal),
              !LiveRevision.isCorrection(words), !Boundary.sensitive(goal),
              !words.hasAny(["别","不要","取消","停下","先停","改成","换成","不用","不对","重来"]) else { return .unrelated }
        if body.captures(#"(?:你|你现在|现在)?(?:在干嘛|在干什么|在做什么|还在做吗|还在处理吗|怎么还没好|好了没|好了没有|进度怎么样|做到哪了|怎么这么慢)(?:啊|呢|呀)?"#) != nil {
            return .same
        }
        if body.captures(#"你(?:现在)?(?:在|在干|在做|为|为什|为什么|为啥|怎么)(?:还|还没|还不|不|没)?"#) != nil {
            return .growing
        }
        guard let previous = BrowserClause.restatement(goal), !previous.partial,
              let parts = body.captures(#"(?:你)?(?:为什么|为啥|怎么)(?:还)?(?:不|没有|没)(?:搜|搜索)(?:呢|呀|啊)?(?:[?？,，。]+(.*))?"#)
        else { return .unrelated }
        if parts[1].isEmpty { return .same }
        return previous.clause.echo(parts[1])
    }

    // Compare only the last *undispatched* clause. Never normalize spelling
    // inside a value, a query or a label. A shared prefix can hold the
    // consumer while speaking, but cannot acknowledge the new request.
    static func pendingEcho(_ words:String, goal:String) -> BrowserClause.Echo {
        guard !words.isEmpty, words.count <= 240, !goal.isEmpty, goal.count <= 240,
              !LiveRevision.literal(goal), !LiveRevision.literal(words),
              !LiveRevision.isCorrection(words), !LiveRevision.hasFollowup(words),
              !LocalIntent.isAsideOrRefusal(goal), !Boundary.sensitive(goal),
              !SpokenContinuation.needsObject(goal) else { return .unrelated }
        let punctuation = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"，,。！!"))
        let original = goal.trimmingCharacters(in:punctuation)
        let now = words.trimmingCharacters(in:punctuation)
        guard !now.isEmpty, !original.isEmpty, !now.hasAny(["再","另","重新","重复","又","还要","接着","不要","别","不","？","?","取消","改成","换成","继续","停下"]) else { return .unrelated }
        if now.utf8.elementsEqual(original.utf8) { return .same }
        if original.utf8.starts(with:now.utf8) { return .growing }
        let excluded = ["搜","查询","查找","输入","填写","写","发送","命名","叫做","名为","「","“","‘","《","【","\"","'","，",","]
        guard !original.hasAny(excluded), !now.hasAny(excluded) else { return .unrelated }
        func operation(_ text:String) -> String {
            var value = text
            for polite in ["麻烦你","请你","麻烦","请","帮我","给我"] where value.hasPrefix(polite) {
                value.removeFirst(polite.count)
            }
            if let last = value.last, "吧呀啊嘛".contains(last) { value.removeLast() }
            return value
        }
        let a = operation(original), b = operation(now)
        guard !b.isEmpty, a.hasPrefix("把") || SpeechLexicon.command.begins(a) else { return .unrelated }
        if a.utf8.elementsEqual(b.utf8) { return .same }
        if a.utf8.starts(with:b.utf8) { return .growing }
        // Elision is directional. An explicit change to another group,
        // an ordinal or a narrowed range is always a new instruction.
        if a.hasPrefix("把这些"), b.hasPrefix("把"), a.hasAny(["都","全部"]),
           !a.hasAny(["第","其中","只","除了","当前","选中","选定"]) {
            let shorter = "把" + String(a.dropFirst(3))
            if shorter.utf8.elementsEqual(b.utf8) { return .same }
            if shorter.utf8.starts(with:b.utf8) { return .growing }
        }
        return .unrelated
    }

    static func current(_ goal:String, after navigation:String?) -> String {
        if let matched = BrowserClause.restatement(goal), !matched.partial,
           matched.original.count < goal.trimmed.count, BrowserClause(goal) == nil {
            return matched.original
        }
        guard !LiveRevision.literal(goal), !Boundary.sensitive(goal) else { return goal }
        // ASR can append a comparison without inserting a turn separator.
        // Only remove an exact movement that has a displacement receipt.
        if let navigation, !navigation.isEmpty, goal.utf8.starts(with:navigation.utf8),
           goal.count > navigation.count, SpeechSyntax.ViewportStep(navigation)?.canFinish == true ||
                LiveCommand.parsedScrollLines(navigation) != nil {
            let raw = String(goal.dropFirst(navigation.count))
            let tail = raw.hasPrefix(split) ? String(raw.dropFirst(split.count)) : raw
            if ViewRequirement(tail)?.comparison == true, !LocalIntent.isAsideOrRefusal(tail),
               !LiveRevision.isCorrection(tail), !ConversationCue.hasReplacement(tail) { return tail }
        }
        guard goal.contains(split) else { return goal }
        var remaining = goal
        if let navigation, !navigation.isEmpty, goal.hasPrefix(navigation + split) {
            let tail = String(goal.dropFirst(navigation.count + split.count))
            if let next = tail.components(separatedBy:split).first, !next.trimmed.isEmpty,
               !LocalIntent.isAsideOrRefusal(next), !LiveRevision.isCorrection(next),
               !SpokenContinuation.preamble(next), !SpokenContinuation.scopeOnly(next),
               !SpokenContinuation.needsObject(next),
               SpeechLexicon.command.begins(SpokenContinuation.afterLead(next)) || Search(next) != nil {
                remaining = tail
            }
        }
        var active = [String]()
        for clause in remaining.components(separatedBy:split) {
            if let last = active.last, !clause.isEmpty, !LiveRevision.hasFollowup(clause),
               !LocalIntent.isAsideOrRefusal(clause), !ConversationCue.hasReplacement(clause) {
                let body = clause.normalized.trimmingCharacters(in:SpeechLexicon.edge)
                if urgency(clause) && !SpokenContinuation.needsObject(last) { continue }
                if let previous = Search(last), !previous.term.isEmpty {
                    if body.captures(#"(?:你|请)?(?:搜|搜索|查找)(?:啊|呀|吧|一下)?"#) != nil { continue }
                    if let revised = Search(clause), !revised.term.isEmpty,
                       !clause.hasAny(["再","重","另外","还要","另开","新开"]),
                       (revised.scope == previous.scope || revised.scope.isEmpty),
                       previous.term == revised.term, clause.trimmed.hasSuffix(previous.term),
                       last.trimmed.hasSuffix(previous.term) { continue }
                }
            }
            active.append(clause)
        }
        return active.joined(separator:split)
    }

    // A clicked page is evidence for a single navigation, not proof that a
    // composite task finished. Never advance this boundary on a wait or a tap alone.
    static func navigation(_ goal:String) -> String? {
        guard !goal.contains(split), !LiveRevision.literal(goal), !Boundary.sensitive(goal),
              !LiveRevision.hasFollowup(goal), !LocalIntent.isAsideOrRefusal(goal) else { return nil }
        let part = goal.components(separatedBy:"不是").last ?? goal
        let key = SpokenContinuation.afterLead(part)
        guard let target = key.captures(#"(?:打开|点开|进入|切换到|切到|点击)(.{1,55})"#)?[1],
              !target.hasAny(["然后","并且","之后","再","并","同时","以及","如果","不要","别","接着","，",",","。","；",";"]),
              !target.hasAny(SpeechLexicon.commands.filter { $0 != "搜索" }) else { return nil }
        return goal
    }

    struct Search {
        let scope:String
        let term:String
        init?(_ raw:String) {
            guard raw.count <= 256, !LiveRevision.literal(raw), !LiveRevision.hasFollowup(raw),
                  !Boundary.sensitive(raw), !LocalIntent.isAsideOrRefusal(raw),
                  !ConversationCue.hasReplacement(raw) else { return nil }
            let key = SpokenContinuation.afterLead(raw)
            let verb = #"(?:搜索|搜一搜|搜|查找|检索)(?:一下)?"#
            let field = #"(?:搜索框|搜索栏|检索框|查找框)"#
            let pre = #"((?:在|从)?(?:这个|当前|页面上方的|顶部的)?(?:呃|嗯)?[,，]?"# + field + #")(?:里面|里|中|内)?"#
            if let m = key.captures(pre + "(?:" + verb + "(.*))?") {
                scope = m[1]; term = m[2]
            } else if let m = key.captures(verb + "(.*)") {
                scope = ""; term = m[1]
            } else if let m = key.captures(#"进行(?:一个|一次)?(.+?)的(?:搜索|查找|检索)(?:啊|呀|吧)?"#) {
                scope = ""; term = m[1]
            } else { return nil }
            guard !term.hasAny(SpeechLexicon.links + SpeechLexicon.commands + SpeechLexicon.brakes),
                  !term.hasAny(["不要","改成","换成","别","如果","除非","取消","不是","按钮","提交","确定","回车","发送"]) else { return nil }
        }
    }

    /// Confine a prefix comparison to the current utterance. A correction in
    /// an already admitted *earlier* clause must not poison all later deltas.
    static func growing(_ next:String, after old:String) -> Bool {
        guard next.hasPrefix(old), next != old, !next.dropFirst(old.count).contains(split) else { return false }
        let a = RequestContinuity.latest(old), b = RequestContinuity.latest(next)
        return LiveRevision.continues(b,after:a)
    }

    /// A status question about a still-running comparison does not supersede
    /// its requested rank. A number, qualifier or different operation does.
    static func comparisonReminder(_ update:String, of previous:String) -> Bool {
        guard ExecutionFeatures.prepareFields, let view = ViewRequirement(previous), view.comparison,
              !LiveRevision.literal(update), !Boundary.sensitive(update), !ConversationCue.cutsLiveInput(update),
              !ConversationCue.hasReplacement(update) else { return false }
        let delta = update.hasPrefix(previous) ? String(update.dropFirst(previous.count)) : update
        let phrase = delta.normalized.trimmingCharacters(in:SpeechLexicon.edge.union(CharacterSet(charactersIn:"?？")))
        if update.hasPrefix(previous), !previous.isEmpty, view.singleScreen,
           MetricComparison.supports(goal:view.words),
           phrase.captures(#"的?(?:那|这)一?[个项条张款部](?:呢|啊|呀|嘛)?"#) != nil { return true }
        return phrase.captures(#"(?:到底|所以|究竟)?(?:是|指的是)?哪一?[个项条张款部](?:呢|啊|呀|嘛)?"#) != nil
    }

    static func fieldExtension(_ next:String, after old:String) -> Bool {
        guard !SpokenSubject.changesLocation(next,after:old) else { return false }
        if ExecutionFeatures.prepareFields, let a = SpokenSubject.inRequest(old), a.isLookup,
           let b = SpokenSubject.inRequest(next), b.isLookup, a.location == b.location,
           a.scope == b.scope, a.value != b.value, b.value.hasPrefix(a.value),
           !LiveRevision.hasFollowup(next), !LiveRevision.isCorrection(next),
           !a.scope.hasAny(["打开","切换","新建","地址栏"]), !b.value.hasAny(["取消","提交","不要","改为","换成"]),
           RequestContinuity.latest(next).hasPrefix(RequestContinuity.latest(old)) { return true }
        if growing(next,after:old), SpokenSubject.changing(next,after:old),
           let subject = SpokenSubject(old), subject.scope.hasAny(["搜索","搜查","查找","检索","搜"]),
           !subject.scope.hasAny(["然后","新建","切换","打开","地址栏"]) { return true }
        guard growing(next,after:old), let a = Search(RequestContinuity.latest(old)),
              let b = Search(RequestContinuity.latest(next)), !a.scope.isEmpty else { return false }
        // The location may be reused, never the earlier query text.
        return b.scope == a.scope && (a.term.isEmpty || b.term.hasPrefix(a.term))
    }
}
