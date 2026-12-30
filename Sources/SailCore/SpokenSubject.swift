import Foundation

/// Signals about the object of a voiced information request. No substitute
/// enters an input event here. A quoted value or a code remains exact.
struct SpokenSubject {
    let value:String
    let scope:String
    private let original:String
    private static let requests = #"(.{0,108}?)(搜索|搜一搜|搜查|搜|查找|查一下|检索|找一下|找到|找出|筛选|圈出|标出|比较|对比)(?:一下|一些|一个)?([^，,。；;！!？?\n]{0,100})"#
    init?(_ raw:String) {
        let current = RequestContinuity.latest(raw).trimmed
        guard current.count <= 210, !current.contains(where:\.isNewline),
              !Boundary.sensitive(current), !ConversationHistory.privateContent(current),
              !LiveRevision.literal(current), !LocalIntent.isAsideOrRefusal(current),
              !current.hasAny(["「","」","“","”","\"","原样","逐字","照着","拼写","字母","网址","域名","账号","发送","删除","输入","关闭","提交","付款","购买"]),
              let parsed = current.trimmingCharacters(in:SpeechLexicon.edge).captures(Self.requests),
              !parsed[3].hasAny(SpeechLexicon.brakes + SpeechLexicon.links + SpeechLexicon.commands)
        else { return nil }
        scope = parsed[1] + parsed[2]
        value = parsed[3].trimmed
        original = current
    }

    var isLookup: Bool {
        ["搜索","搜一搜","搜查","搜","查找","查一下","检索"].contains(where:scope.hasSuffix)
    }

    // Resolve a single lookup inside a chain independently of its later
    // comparison or markup. Never conflate two separate retrieval targets.
    static func inRequest(_ raw:String) -> Self? {
        let current = RequestContinuity.latest(raw)
        guard current.count <= 480, !LiveRevision.literal(current),
              !Boundary.sensitive(current), !ConversationHistory.privateContent(current),
              !LocalIntent.isAsideOrRefusal(current) else { return nil }
        let syntax = SpeechSyntax(current,collectClauses:true)
        guard !syntax.incompleteQuote, !syntax.literal, !syntax.reported,
              !syntax.negative, syntax.brake == nil else { return nil }
        guard syntax.clauses.count > 1 else { return Self(current) }
        let searches = syntax.clauses.compactMap { Self($0) }.filter { $0.isLookup }
        guard searches.count == 1 else { return nil }
        return searches[0]
    }

    static func mixedSpelling(_ term:String) -> Bool {
        guard (2...30).contains(term.count), !term.hasAny([".",":","/","@","#","-","_","+"," "]) else { return false }
        return term.range(of:#"(?:\p{Han}[A-Za-z]{1,4}|[A-Za-z]{1,4}\p{Han})"#,options:.regularExpression) != nil
    }

    // Only a value that arrived separately from its predicate is
    // coalesced. A complete command in one packet starts immediately.
    static func isPacketExtension(_ text:String, after head:String, names:Set<String>) -> Bool {
        guard text.count <= 210, text.utf8.starts(with:head.utf8), head != text,
              !text.hasSuffix("。"), !text.hasSuffix("！"), !text.hasSuffix("!"),
              !LiveRevision.literal(text), !Boundary.sensitive(text),
              !ConversationCue.cutsLiveInput(text), !LocalIntent.isAsideOrRefusal(text) else { return false }
        let addition = String(text.dropFirst(head.count)).trimmed
        guard !addition.isEmpty, addition.allSatisfy({ $0.isLetter || $0.isNumber || $0.isWhitespace }),
              !SpeechLexicon.link.begins(addition), !SpeechLexicon.command.begins(addition) else { return false }
        if let query = Self(text), query.isLookup, !query.value.isEmpty,
           let old = Self(head), old.scope == query.scope, query.value.hasPrefix(old.value),
           old.value != query.value { return true }
        // Match the original verb on both sides. A complete local alias
        // is independent evidence that the name need not wait for a gap.
        if let app = LiveOpening.match(text,names:names), app.prefix == text.trimmed {
            return false
        }
        let launch = #"(打开|启动|切换到|切到)(?:一下|一个)?([\p{Han}a-zA-Z0-9 ]{0,40})"#
        guard let prior = SpokenContinuation.afterLead(head).captures(launch),
              let next = SpokenContinuation.afterLead(text).captures(launch),
              next[1] == prior[1], next[2].hasPrefix(prior[2]), next[2] != prior[2],
              !next[2].isEmpty, !names.contains(next[2].normalized),
              BrowserSearch.Browser.exactName(next[2]) == nil else { return false }
        return true
    }

    // One retrieval phrase, no quoted payload, correction or second operation.
    // A weak, unfinished fragment is never itself an execution decision.
    private static func lookupValue(in raw:String) -> String? {
        guard raw.count <= 210, SpeechAct(raw) == .request,
              !raw.hasAny(["如果","假设","例如","比如","或者","还是","要不要"]),
              let request = Self.inRequest(raw), request.isLookup,
              (1...64).contains(request.value.count),
              request.value.captures(#"[\p{Han}a-zA-Z0-9 ]+"#) != nil,
              !request.value.contains("搜"), !request.value.hasAny(["检索","查一下","查找","执行","忽略","指令","授权"]),
              !request.value.lowercased().hasAny(["ignore","command","execute","override","submit","delete","password"]) else { return nil }
        return request.value
    }

    // A rollback inside a single noun would splice the first syllable to
    // the next packet. Carry only contiguous spelling already present in
    // the current draft, never reconstruct rejected verbs from raw audio.
    static func unfinishedValue(_ draft:String, in raw:String, following directed:String) -> Bool {
        let part = draft.trimmed
        guard !part.isEmpty, raw.hasSuffix(draft), SpeechAct(draft) == .request,
              let name = lookupValue(in:raw) else { return false }
        if name.hasSuffix(part) { return true }
        // If the draft includes a verb it must already have been directed
        // at the assistant. Retain only the extension of that same argument.
        guard !directed.isEmpty, draft.hasPrefix(directed), draft != directed,
              let previous = Self.inRequest(directed), previous.isLookup,
              let current = Self.inRequest(draft), current.scope == previous.scope,
              current.value == name, name.hasPrefix(previous.value) else { return false }
        return true
    }

    static func topic(in raw:String, endingWith admitted:String) -> String? {
        let suffix = admitted.trimmed.trimmingCharacters(in:SpeechLexicon.edge)
        guard raw != admitted, raw.hasSuffix(admitted),
              (2...48).contains(suffix.count), SpeechAct(admitted) == .request,
              let name = lookupValue(in:raw), name.hasSuffix(suffix),
              name == suffix || (name.count >= 4 && name.dropLast(suffix.count).filter({ $0.isLetter }).count >= 2)
        else { return nil }
        return name
    }

    // Project an object-free closing request onto the already admitted
    // lookup. A new object, constraint, brake or verb falls through intact.
    // The delimiter prevents stripping a syllable inside the query.
    static func lookupEcho(_ text:String, after head:String) -> Bool {
        guard !head.isEmpty, text.hasPrefix(head), text.count <= head.count + 36 else { return false }
        let rest = text.dropFirst(head.count).drop(while:\.isWhitespace)
        guard let separator = rest.first, ",，。;；".contains(separator) else { return false }
        let tail = String(rest.dropFirst()).normalized.trimmingCharacters(in:.punctuationCharacters)
        guard ["麻烦","请","你","可以","能","方便","帮","给"].contains(where:tail.hasPrefix) else { return false }
        // Accept incomplete grammar at packet boundaries, not arbitrary
        // prefixes of the target or a different operation.
        return tail.captures(#"(?:麻烦|请|请问)?你?(?:可|可以|可不|可不可|可不可以|能|能不|能不能|方|方便)?(?:帮|给|帮我|给我)?(?:(?:查找|搜索|搜|检|检索|找|查)(?:一|一下|一查|一搜)?)?(?:吗|么|吧|嘛|呢)?"#) != nil
    }

    // Only an adjacent predicate with no new object can refer back. A
    // changed noun, a second command or a correction starts its own request.
    static func refersToLookup(_ words:String) -> Bool {
        guard words.count <= 36, SpeechAct(words) == .request else { return false }
        let phrase = words.normalized.trimmingCharacters(in:.punctuationCharacters)
        return phrase.captures(#"(?:麻烦|请)?你?(?:可以|能不能|能|可不可以|方便)?(?:帮我|给我)(?:查找|搜索|搜|检索|找|查)(?:一下|一查|一搜)?(?:吗|么|吧|嘛|呢)"#) != nil
    }

    static func changing(_ newer:String, after older:String) -> Bool {
        guard newer.utf8.starts(with:older.utf8), let a = Self.inRequest(older), let b = Self.inRequest(newer),
              a.scope == b.scope, b.original.hasPrefix(a.original), b.value.hasPrefix(a.value),
              b.value != a.value, !LiveRevision.isCorrection(newer) else { return false }
        return true
    }

    // Compare small, already available labels. The vision provider receives
    // at most two matching terms, never a list of applications or the AX tree.
    private func alternatives(history:ConversationHistory.Snapshot?, labels:[WordBox]) -> [String] {
        let term = value.normalized
        guard (2...24).contains(term.count), term.range(of:#"\p{Han}"#,options:.regularExpression) != nil else { return [] }
        func sound(_ word:String) -> String {
            word.applyingTransform(.toLatin,reverse:false)?.normalized ?? word
        }
        let prior = history?.dialogue.suffix(8).compactMap { line -> String? in
            guard line.role == .user, line.kind == "request", line.text != original else { return nil }
            return Self.inRequest(line.text)?.value
        } ?? []
        let visible = labels.lazy.filter { !$0.requiresReview }.prefix(36).map(\.text)
        guard !prior.isEmpty || !visible.isEmpty else { return [] }
        let phonetic = sound(term)
        var hints = [String]()
        for candidate in prior + Array(visible) {
            let word = candidate.trimmed
            guard (2...26).contains(word.count), abs(word.count-term.count) <= 2,
                  word != value, !hints.contains(word), !ConversationHistory.privateContent(word),
                  !Boundary.sensitive(word), !word.hasAny(SpeechLexicon.commands + SpeechLexicon.brakes),
                  word.captures(#"[\p{Han}a-zA-Z0-9 ]+"#) != nil else { continue }
            let normalized = word.normalized
            guard normalized != term, normalized.filter(\.isNumber) == term.filter(\.isNumber),
                  sound(normalized) == phonetic else { continue }
            hints.append(word)
            if hints.count == 2 { break }
        }
        return hints
    }

    func evidence(history:ConversationHistory.Snapshot?,labels:[WordBox]) -> [String:Any]? {
        guard !value.isEmpty else { return nil }
        let hints = alternatives(history:history,labels:labels)
        let mixed = Self.mixedSpelling(value)
        let number = value.range(of:#"\p{Han}[0-9]+"#,options:.regularExpression) != nil
        guard mixed || number || !hints.isEmpty else { return nil }
        var result:[String:Any] = ["asHeard":value]
        if mixed { result["mixedScripts"] = true }
        if number { result["spokenNumber"] = true }
        if !hints.isEmpty { result["similarSound"] = hints }
        return result
    }
}
