import Foundation

/// Compare intent only inside one running task. Never erase numbers, object
/// qualifiers, search terms or literal input when comparing destinations.
enum StepContinuity {
    // Compare a new turn to the unfinished work, including intervals between
    // two inputs. Do not edit the actual utterance or any dictated value.
    private static func commandBody(_ text: String) -> String {
        let trim = CharacterSet(charactersIn:"，,。！!").union(.whitespacesAndNewlines)
        var body = text.trimmingCharacters(in:trim)
        for _ in 0..<12 {
            guard let prefix = ["麻烦你","请你","帮我","给我","现在","好的","呃","嗯","哦","噢","好","对","先","请","你"]
                .first(where: { body.hasPrefix($0) }) else { break }
            body = String(body.dropFirst(prefix.count)).trimmingCharacters(in:trim)
        }
        return body
    }

    static func ongoing(_ words: String, goal: String) -> BrowserClause.Echo {
        // This is only called with a live unfinished owner. A question
        // about the pending winner must not start a second comparison.
        if PlanningFocus.comparisonReminder(words,of:goal) { return .same }
        if ExecutionFeatures.prepareFields, words.count < 10,
           commandBody(words).captures(#"(?:是|是哪|是哪一|哪|哪一|到底是|指的是)"#) != nil,
           ViewRequirement(goal)?.comparison == true { return .growing }
        if SpokenSubject.refersToLookup(words), let active = SpokenSubject(goal), active.isLookup,
           !active.value.isEmpty, !LiveRevision.hasFollowup(goal), SpeechAct(goal) == .request {
            return .same
        }
        // A reminder may repeat an entire ordered chain, including the
        // internal “then”. Never strip a leading request to do it again.
        if !words.isEmpty, words.count <= 240, goal.count <= 240 {
            let body = commandBody(words)
            if body.utf8.elementsEqual(commandBody(goal).utf8), SpeechLexicon.command.begins(body),
               LiveRevision.hasFollowup(body), plain(body), !Boundary.sensitive(body),
               !SpokenContinuation.needsObject(body), !ConversationCue.cutsLiveInput(words) {
                return .same
            }
        }
        guard !words.isEmpty, words.count <= 240, !LiveRevision.literal(goal),
              !LiveRevision.literal(words), !ConversationCue.cutsLiveInput(words),
              !ConversationCue.hasReplacement(words), !words.hasAny(["再","重来","重新","另","重复","又","继续","还是","换","不","别","停","取消","?","？"])
        else { return .unrelated }
        let next = commandBody(words)
        // A hesitation is not an instruction. This path is never used to
        // answer a question or to confirm a paused operation.
        if next.isEmpty, words.hasAny(["呃","嗯","哦","噢"]) { return .same }
        let old = commandBody(goal)
        guard !next.isEmpty, !old.isEmpty, plain(old), plain(next),
              !LiveRevision.hasFollowup(old), !LiveRevision.hasFollowup(next),
              !Boundary.sensitive(old), !Boundary.sensitive(next),
              !SpokenContinuation.needsObject(old), SpeechLexicon.command.begins(old)
        else { return .unrelated }
        if old.utf8.elementsEqual(next.utf8) { return .same }
        if old.utf8.starts(with:next.utf8) { return .growing }
        // Search terms and literal text include their own punctuation.
        if let a = Direction(old), let b = Direction(next), a.verb == b.verb,
           !a.object.isEmpty, !b.object.isEmpty, a.object.utf8.elementsEqual(b.object.utf8) {
            return .same
        }
        return .unrelated
    }

    // During a same-turn extension only the focus step survives, never
    // a previous value, submit button or click inferred from coordinates.
    static func reusableFocus(_ instruction: Instruction) -> Bool {
        guard case .direct(let step) = instruction, case .click(_, .single) = step.action,
              !step.needsPermission, step.replyPin == nil, step.destinationWindow == nil,
              let label = step.target?.normalized else { return false }
        return ["搜索框","搜索栏","查找框","检索框","searchbox","searchfield","searchbar"].contains(label)
    }

    private static let overrides = ["不要","不对","不用","先别","取消","放弃","停下","暂停","等一下","换成","改为","改成","改到","换一个","改一下","重来","重新","再来","再做","再点","再按","再关","再开","再搜","一次","另一个","重复","如果","除非","而是","别","?","？"]
    private static func plain(_ text: String) -> Bool {
        guard (1...360).contains(text.count), !text.hasAny(overrides),
              !LiveRevision.isCorrection(text), !ConversationCue.hasReplacement(text),
              !LocalIntent.isAsideOrRefusal(text), !LiveRevision.literal(text) else { return false }
        let grammar = SpeechSyntax(text)
        return !grammar.negative && !grammar.reported && !grammar.replacement &&
            grammar.brake == nil && !grammar.incompleteQuote
    }

    private struct Direction {
        let verb:String
        let object:String
        init?(_ words:String) {
            let verbs = #"(关闭|关掉|关上|关|打开|点开|点击|点一下|点|选中|选择|圈出来|圈出|标出来|标出|放大|缩小|隐藏|最小化|展开|收起|切换到|切到|退出)"#
            let text = words.normalized.trimmingCharacters(in:SpeechLexicon.edge)
            let lead = #"(?:麻烦你?|请你?|你|给我|帮我|现在|赶紧|快点|快一点){0,5}"#
            let end = #"(?:一下)?[啊呀吧啦嘛]?"#
            let action:String
            if let m = text.captures(lead + verbs + #"([^，,。?!？]*?)"# + end) {
                action = m[1]
                object = m[2]
            } else if let m = text.captures(lead + #"(?:把|将)?([^，,。?!？]+?)(?:给我|帮我)?"# + verbs + end) {
                object = m[1]
                action = m[2]
            } else { return nil }
            switch action {
            case "关闭","关","关上","关掉": verb = "关闭"
            case "点","点一下","点击": verb = "点击"
            case "打开","点开": verb = "打开"
            case "选择","选中": verb = "选择"
            case "圈出来","圈出": verb = "圈出"
            case "标出来","标出": verb = "标出"
            case "切换到","切到": verb = "切换到"
            default: verb = action
            }
        }
    }

    static func reminder(_ words:String, of goal:String, unissued:Bool) -> Bool {
        // Activation is idempotent while its owner is still working.
        // A request for a new window or another activation is distinct.
        if words.trimmed.utf8.elementsEqual(goal.trimmed.utf8),
           BrowserClause.opening(goal) != nil { return true }
        if PlanningFocus.urgency(words) { return true }
        if case .same = PlanningFocus.progress(words,goal:goal) { return true }
        guard plain(words), plain(goal), !LiveRevision.hasFollowup(words),
              !LiveRevision.hasFollowup(goal), !words.normalized.hasPrefix("再") else { return false }
        if unissued, case .same = PlanningFocus.pendingEcho(words,goal:goal) { return true }
        if let a = Direction(goal), let b = Direction(words), a.verb == b.verb, !a.object.isEmpty {
            if b.object.isEmpty { return true }
            if unissued && a.object == b.object { return true }
        }
        guard unissued, let a = WorkspaceCommand(goal), let b = WorkspaceCommand(words) else { return false }
        return a == b
    }

    // A conjunction can add a second action without taking ownership of the
    // first. By contrast, a longer argument ("搜索 A" -> "搜索 AB") cannot.
    static func keepsHead(_ instruction:Instruction, previous:String, revised:String, replacing:Bool) -> Bool {
        guard plain(previous), !Boundary.sensitive(previous), !SpokenContinuation.needsObject(previous),
              !LiveOpening.unfinished(previous), plain(revised), !Boundary.sensitive(revised) else { return false }
        if replacing {
            guard LiveRevision.separatedStep(in:revised) == previous ||
                    (LiveRevision.continues(revised,after:previous) &&
                     String(revised.dropFirst(previous.count)).trimmingCharacters(in:SpeechLexicon.edge)
                        .range(of:#"^(然后|接着|之后|随后|并且|再帮我|顺便)"#, options:.regularExpression) != nil)
            else { return false }
        } else {
            let tail = revised.normalized.trimmingCharacters(in:SpeechLexicon.edge)
            guard tail.range(of:#"^(然后|接着|之后|随后|并且|再帮我|顺便)"#,options:.regularExpression) != nil,
                  SpeechAct(revised) == .request else { return false }
        }
        switch instruction {
        case .locate: return true
        case .direct(let item):
            guard !item.needsPermission, !Boundary.sensitive(item.target ?? ""),
                  !Boundary.sensitive(item.reason) else { return false }
            switch item.action {
            case .click(_, .single), .hover, .scroll, .launch, .paint, .otherWindow: return true
            case .key(let key):
                return ["command+l","command+f","command+t","command+n","tab","down","up","left","right"].contains(key.description)
            default: return false
            }
        default: return false
        }
    }
}
