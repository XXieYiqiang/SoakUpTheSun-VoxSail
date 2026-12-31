import Foundation

/// A complete app name at the start of an admitted, still live utterance.
/// Neither a preview nor an unconstrained model string can select an app.
struct LiveOpening: Sendable {
    let prefix: String
    let name: String

    private static let breaks = CharacterSet(charactersIn: " ，,。！!、；;")
    private static let qualifiers = [
        ["一下","一个"], ["我的","我"], ["默认的","默认"]
    ]

    // Only consume a qualifier after checking the literal alias. For
    // example an installed name can start with a possessive pronoun.
    private static func resolve(_ raw: String, accepts: (String) -> Bool) -> String? {
        var name = raw.trimmed
        if accepts(name) { return name }
        for group in qualifiers {
            guard let token = group.first(where:name.hasPrefix) else { continue }
            name = String(name.dropFirst(token.count)).trimmed
            if accepts(name) { return name }
        }
        return nil
    }

    private static func plausible(_ raw: String) -> Bool {
        (1...40).contains(raw.count) && raw.contains(where:\.isLetter) &&
            raw.allSatisfy { $0.isLetter || $0.isNumber || " .+-_".contains($0) }
    }

    private static func launchRequest(_ words: String) -> Bool {
        (3...600).contains(words.count) && !words.contains(where:\.isNewline) &&
            !words.hasAny(["？","?","如果","假设","比如","举例","例如","或者","还是"]) &&
            !Boundary.sensitive(words) && !LocalIntent.isAsideOrRefusal(words) &&
            !ConversationCue.hasReplacement(words) && !ConversationCue.cutsLiveInput(words) &&
            !LiveRevision.literal(words) && SpeechAct(words) == .request
    }

    /// Native activation consumes one exact clause from the original
    /// transcript. Unknown names and ambiguous tails stay with the planner.
    static func exact(_ words: String, accepts: (String) -> Bool) -> LiveOpening? {
        let raw = words.trimmed
        guard raw.count <= 160, launchRequest(raw) else { return nil }
        // Object-first speech still has to name an exact installed app.
        // Keep the original spelling for ownership and receipt matching.
        let clause = SpokenContinuation.commandBody(raw[...])
        if let verb = SpokenContinuation.objectPredicate(raw), verb == "打开",
           clause.hasSuffix(verb), clause.first == "把" || clause.first == "将" {
            let target = String(clause.dropFirst().dropLast(verb.count)).trimmed
            guard plausible(target), accepts(target), Boundary.permitsAppName(target) else { return nil }
            return LiveOpening(prefix:raw,name:target)
        }
        guard let body = SpokenContinuation.launchBody(raw), !body.isEmpty else { return nil }
        var subject = LiveRevision.rawHead(body)
        let end = String(raw[..<body.startIndex])
        for _ in 0...1 {
            if let name = resolve(subject,accepts:accepts), Boundary.permitsAppName(name) {
                return LiveOpening(prefix:end + subject,name:name)
            }
            guard let last = subject.last, SpeechLexicon.particles.contains(last) else { break }
            subject = String(subject.dropLast()).trimmed
        }
        return nil
    }

    static func match(_ words: String, names: Set<String>) -> LiveOpening? {
        guard !names.isEmpty else { return nil }
        return exact(words) { names.contains($0.normalized) }
    }

    static func leadingApp(_ words:String, names:Set<String>) -> (LiveOpening,Bool)? {
        guard !names.isEmpty, words.count <= 600 else { return nil }
        if let app = match(words,names:names) { return (app,false) }
        guard let body = SpokenContinuation.launchBody(words), !body.isEmpty,
              launchRequest(words) else { return nil }
        if let link = SpeechSyntax(words).firstLink, link > body.startIndex,
           let app = match(LiveRevision.rawHead(words[..<link]),names:names),
           let rest = remainder(in:words,after:app.prefix) {
            return (app,!unfinished(rest))
        }
        // A named control after a pause must still be resolved in the
        // launched app. Never treat the control's name as a destination.
        guard let split = body.firstIndex(where:{ ",，。；;".contains($0) }),
              let app = match(String(words[..<split]),names:names),
              words.hasPrefix(app.prefix),
              ClickAlignment.buttonAfterPause(String(words.dropFirst(app.prefix.count))) != nil else { return nil }
        return (app,true)
    }

    /// A short replacement can change the object of a completed launch,
    /// never an input, a search term, a document or a compound instruction.
    static func replacingApplication(_ raw:String, after prior:Trip, names:Set<String>) -> String? {
        guard (2...40).contains(raw.count), prior.mode == .automatic, !prior.rehearsal,
              !prior.inspectionOnly, prior.steps.count == 1, prior.steps.first?.delivery == .desktop,
              let launched = prior.speechCoverage.launched,
              prior.speechCoverage.acted == prior.goal,
              let destination = namedDestination(prior.goal), !destination.more,
              destination.name.normalized == launched.normalized,
              !raw.contains(where:\.isNewline), !LocalIntent.isAsideOrRefusal(raw),
              !LiveRevision.literal(raw) else { return nil }
        let name = LiveRevision.rawHead(raw[...]).trimmed, key = name.normalized
        guard key.count >= 2, key != launched.normalized, names.contains(key),
              !names.contains(where:{ $0 != key && $0.hasPrefix(key) }),
              !Boundary.sensitive(name), Boundary.permitsAppName(name),
              let verified = match("打开"+name,names:names), verified.name.normalized == key else { return nil }
        return verified.prefix
    }

    /// Select only an application. No provisional transcript is used
    /// as a URL, query, key sequence or executable path.
    static func desktop(_ words: String, names: Set<String>) -> (app: LiveOpening, needsScreen: Bool)? {
        guard (2...600).contains(words.count), !words.contains(where:\.isNewline),
              !LocalIntent.isAsideOrRefusal(words), !Boundary.sensitive(words),
              !words.hasAny(["取消","算了","改成","改为","换成","不对","不要","别","如果","假设","比如","举例"])
        else { return nil }
        // Keep a leading “然后” with the command. Only a connector after
        // the verb can separate its subject from the next instruction.
        if let app = leadingApp(words,names:names) { return app }
        let first = SpeechSyntax(words).firstLink.map { LiveRevision.rawHead(words[..<$0]) } ?? words.trimmed
        guard let clause = BrowserClause(first) ?? BrowserClause(words) else { return nil }
        let name = (clause.browser ?? .system).name
        guard names.contains(name.normalized) else { return nil }
        return (LiveOpening(prefix:first,name:name),true)
    }

    /// Unresolved names are hints for spelling stability only. They do not
    /// grant local activation and never replace the words sent to the model.
    static func namedDestination(_ words:String) -> (name:String, more:Bool)? {
        guard words.count <= 600, let body = SpokenContinuation.launchBody(words),
              !body.isEmpty, launchRequest(words), !ScreenReference.needsScreen(words) else { return nil }
        let end = SpeechSyntax(words).firstLink ?? words.endIndex
        guard end > body.startIndex else { return nil }
        var name = LiveRevision.rawHead(words[body.startIndex..<end])
        for group in qualifiers {
            if let token = group.first(where:name.hasPrefix), token != "我" {
                name = String(name.dropFirst(token.count)).trimmed
            }
        }
        guard plausible(name), Boundary.permitsAppName(name) else { return nil }
        return (name,end != words.endIndex)
    }

    /// A strict prefix of an installed name is a poor speculative request.
    /// Never complete the name from this list. An admitted request, even a
    /// short name, still goes through the regular resolver.
    static func partialSpelling(_ destination:(name:String, more:Bool)?, names:Set<String>) -> Bool {
        guard let destination, !destination.more, !names.isEmpty else { return false }
        let key = destination.name.normalized
        guard !key.isEmpty, !names.contains(key) else { return false }
        // A qualifier belongs to the request, not to the alias. Strip it
        // only for prefix detection. Never turn "new X" into "activate X".
        let prefix = ["一个新的","另外一个","另一个","新的","默认的","我的"].first(where:key.hasPrefix)
        let noun = prefix.map { String(key.dropFirst($0.count)) } ?? key
        return !noun.isEmpty && !names.contains(noun) && names.contains { $0.hasPrefix(noun) }
    }

    /// A launch receipt belongs to this browser and its own continuation.
    func followsWithSearch(_ goal: String) -> Bool {
        guard let browser = BrowserSearch.Browser.exactName(name) else { return false }
        if BrowserClause(goal)?.browser == browser { return true }
        guard let rest = Self.remainder(in:goal,after:prefix), !rest.isEmpty else { return false }
        return SpokenSubject(SpokenContinuation.afterLead(rest))?.isLookup == true
    }

    static func remainder(in words: String, after prefix: String) -> String? {
        guard words.hasPrefix(prefix) else { return nil }
        return String(words.dropFirst(prefix.count)).trimmingCharacters(in: breaks)
    }

    static func unfinished(_ clause: String) -> Bool {
        let rest = clause.normalized.trimmingCharacters(in: breaks)
        let head = SpokenContinuation.afterLead(rest)
        return head.isEmpty || ScreenReference.isIncomplete(head) ||
            SpokenContinuation.preamble(rest) || SpokenContinuation.needsObject(head)
    }
}
