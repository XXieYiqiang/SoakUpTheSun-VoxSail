import Foundation

/// Only the Live command can own an action. The other recognizer can
/// dispute a proper noun. It cannot add a word to the operator's input.
package enum NameAgreement {
    package struct Label: Equatable, Sendable {
        let action: String
        let noun: String
        package init?(_ s:String) {
            guard s.count <= 180, !Boundary.sensitive(s), !LiveRevision.literal(s),
                  !ConversationHistory.privateContent(s), !LocalIntent.isAsideOrRefusal(s),
                  !s.hasAny(SpeechLexicon.brakes + SpeechLexicon.revisions + SpeechLexicon.changes) else { return nil }
            if let query = SpokenSubject.inRequest(s), query.isLookup, (2...32).contains(query.value.count),
               query.value.captures(#"[\p{Han}a-zA-Z0-9 ]+"#) != nil {
                action = "lookup"
                noun = query.value
                return
            }
            guard let pieces = s.trimmed.captures(#"(?:[,，。 ]|OK|ok|麻烦|你好|声帆|你|呃|对|好|请|现在|先|帮我|给我|嗯|那|就|然后){0,18}(打开|进入|搜索|搜|查找|查一下|检索|启动)(?:一下)?\s*([\p{Han}a-zA-Z ]{2,32}?)(?:吧|啊|呀)?(?:[,，。！! ]*(?:(?:然后|并且|再|接着|接下来).*)?)"#)
            else { return nil }
            action = pieces[1]
            noun = pieces[2].trimmed
            guard noun.count >= 2, !noun.hasAny(SpeechLexicon.commands + SpeechLexicon.links),
                  Boundary.permitsAppName(noun) else { return nil }
        }
    }
    static func corroboratedTopic(_ remote:String,endingWith admitted:String,local:String?) -> Int? {
        let tail = admitted.trimmed.trimmingCharacters(in:SpeechLexicon.edge)
        guard let local, remote.hasSuffix(tail), !tail.isEmpty,
              let subject = SpokenSubject.inRequest(local), subject.isLookup,
              subject.value.count > tail.count + 1 else { return nil }
        let known = subject.value.normalized
        // A leading modifier may itself be meaningful. Report the length
        // of an exact shared suffix without ever deleting the modifier.
        for lead in 0...min(4,remote.count) {
            if remote.prefix(lead).contains(where: { $0.isNumber }) { break }
            let rest = remote.dropFirst(lead)
            guard rest.count >= tail.count + 2 else { break }
            if String(rest).normalized == known { return rest.count }
        }
        return nil
    }
    package static func disputes(_ remote:String, local:String?) -> Bool {
        guard let local, let heard = Label(remote), let other = Label(local),
              heard.action == other.action else { return false }
        let a = heard.noun.normalized, b = other.noun.normalized
        return !a.hasPrefix(b) && !b.hasPrefix(a)
    }
}

extension ModelPlanner {
    // Matching an existing trusted conversation mention supplies a hint
    // that the planner already had. Never send the second transcript.
    package func checkName(_ remote:String, local:String?, turn:Int) -> Bool {
        guard isPrivateSession, let local, NameAgreement.disputes(remote,local:local),
              let target = NameAgreement.Label(remote), let proposal = NameAgreement.Label(local) else { return false }
        let prior = memory.routing(for:remote).dialogue.reversed().prefix(10)
        let match = prior.first { line in
            guard line.role == .user, line.kind == "request", let n = line.turn, n < turn,
                  let name = NameAgreement.Label(line.text) else { return false }
            return name.action == proposal.action && name.noun.normalized == proposal.noun.normalized
        }
        let previous = match.flatMap { NameAgreement.Label($0.text)?.noun }
        flagUncertainName(turn, target:target, previous:previous)
        return true
    }
}
