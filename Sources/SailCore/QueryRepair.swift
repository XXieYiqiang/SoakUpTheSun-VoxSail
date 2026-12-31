import Foundation

/// A local edit is permitted only when the user identifies a single slot
/// in an information query. The full original spelling stays on the Live
/// decision key. The edited goal is consumed only after that key is admitted.
enum QueryRepair {
    private static let separators = CharacterSet(charactersIn:"，,。！!；;、—").union(.whitespacesAndNewlines)
    private static let digits = "零〇一二两三四五六七八九十百千万亿0123456789"
    static func replacingLocation(_ place:String, in prior:String) -> String? {
        guard SpokenSubject.locationOnly(place) == place, SearchSurface.unqualified(prior),
              let term = BrowserClause(prior)?.query else { return nil }
        let goal = place + "搜索" + term
        guard SearchSurface(goal) == .site, let revised = SpokenSubject.inRequest(goal),
              revised.location == place, revised.value.utf8.elementsEqual(term.utf8) else { return nil }
        return goal
    }

    static func replacingArgument(before: Substring, after: Substring) -> String? {
        guard !before.contains(where: { $0.isNewline }), !after.contains(where: { $0.isNewline }) else { return nil }
        let head = String(before).trimmingCharacters(in:separators)
        let tail = String(after).trimmingCharacters(in:separators)
        guard !tail.isEmpty, head.count <= 480, tail.count <= 240,
              !head.hasAny(SpeechLexicon.brakes + SpeechLexicon.revisions + SpeechLexicon.changes),
              !head.hasAny(["不要","假如","比如","如果","举例","例如","禁止","别","不想","不许","原样","逐字"]),
              !tail.hasAny(["可能","如果","假设","比如","例如","举例","还是","或者","不","别","吗","?","？"]),
              !tail.hasAny(SpeechLexicon.brakes + SpeechLexicon.revisions),
              !Boundary.sensitive(head), !Boundary.sensitive(tail),
              let parts = head.captures(#"(.*(?:搜索一下|搜一搜|搜索|搜一下|查找|检索|查一下))\s*([^，,。；;！!？?\n]+)"#)
        else { return nil }
        let prefix = parts[1], argument = parts[2].trimmed
        guard !LiveRevision.literal(prefix), !prefix.hasAny(["点击","发送","关闭","删除","支付","提交","按下","输入"]),
              !argument.isEmpty, let edit = tail.captures(#"([^，,。；;！!？?\n]{1,64})(.*)"#) else { return nil }
        let replacement = edit[1].trimmed
        let remainder = edit[2]
        guard !replacement.isEmpty, !replacement.hasAny(SpeechLexicon.commands + SpeechLexicon.links),
              ConversationCue.recognize(replacement) == nil,
              replacement.captures(#"[\p{Han}A-Za-z0-9 ]+"#) != nil else { return nil }
        // Preserve the existing unit/rank prefix. A partial number has
        // no effect until the current spelling has its own positive verdict.
        let naked = argument.trimmingCharacters(in:CharacterSet(charactersIn:"“”「」\"‘’"))
        let pattern = "^(.*?)(第|前|后|[Tt][Oo][Pp] *)?([" + digits + "]+)(个|名|条|页|天|年|月|号|集)?$"
        guard let old = naked.captures(pattern), let new = replacement.captures(pattern),
              new[1].isEmpty, new[2].isEmpty || old[2] == new[2],
              new[4].isEmpty || old[4] == new[4], !old[3].isEmpty,
              old[3] != new[3], !old[1].hasAny(SpeechLexicon.commands),
              !old[1].contains(where: { "“”「」\"‘’".contains($0) })
        else { return nil }
        // Restrict the edit to an explicit rank/count or a complete
        // argument. Never rewrite a product code, date or a decimal suffix.
        guard !old[2].isEmpty || !old[4].isEmpty || old[1].isEmpty,
              old[1].last.map({ !".-/:".contains($0) }) ?? true,
              let range = argument.range(of:naked) else { return nil }
        let updated = old[1] + old[2] + new[3] + old[4]
        return prefix + argument.replacingCharacters(in:range,with:updated) + remainder
    }
}
