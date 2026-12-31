import Foundation

/// A literal from the user's command field. It has no decoder and is never
/// advertised as an arbitrary URL argument to a model.
public struct WebsiteVisit: Hashable, Sendable {
    package let url: URL
    let host: String

    package init?(_ command: String) {
        let text = command.trimmed
        guard text.utf8.count <= 768, !text.contains(where: \.isNewline),
              let parts = text.captures(#"(?:(?:请|帮我|请帮我)?\s*(?:打开|访问|前往)(?:一下)?(?:网页|网站|网址)?\s*|open\s+)(https://([a-zA-Z0-9.-]{3,253})(?:/[a-zA-Z0-9_./~-]*)?)"#),
              let url = URL(string: parts[1]), url.scheme?.lowercased() == "https",
              url.host?.lowercased() == parts[2].lowercased(), url.user == nil, url.password == nil,
              url.port == nil, url.query == nil, url.fragment == nil,
              !url.path.contains("//"), !url.pathComponents.contains("..") else { return nil }
        let domain = parts[2].lowercased()
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1, let last = labels.last, last.count >= 2, last.allSatisfy(\.isLetter),
              !["local","localhost","internal","lan","home","arpa","invalid","onion"].contains(String(last)),
              labels.allSatisfy({ (1...63).contains($0.count) && !$0.hasPrefix("-") &&
                  !$0.hasSuffix("-") && !$0.hasPrefix("xn--") }) else { return nil }
        self.url = url
        host = domain
    }
}

/// Native identities from one focused tab strip, never titles or URLs.
package struct BrowserTabRoster: Sendable, Equatable {
    package let tabs: Set<UInt>
    package let current: UInt
    package init?(tabs:[UInt], current:UInt) {
        let members = Set(tabs)
        guard members.count == tabs.count, members.contains(current) else { return nil }
        self.tabs = members
        self.current = current
    }
}

/// A successful browser launch is useful evidence for "then search ...".
/// Resolve the actual app locally. A model-supplied app name, page title or
/// observation from a different call cannot prove which browser is active.
@MainActor public protocol BrowserChecking: WorkSurface {
    func browserIsFrontmost(_ browser: BrowserSearch.Browser) -> Bool
    /// nil means a normal application owns the foreground. A desktop
    /// can launch named apps, but has no window to send input to.
    var desktopLaunchNames: Set<String>? { get }
}

extension BrowserChecking {
    public var desktopLaunchNames: Set<String>? { nil }
}

/// Opt in only when the platform can send a web search to the selected
/// browser without entering text into whichever editor happens to have focus.
@MainActor package protocol BrowserTabRouting: BrowserChecking {
    var frontSearchBrowser: BrowserSearch.Browser? { get }
    func isEmptyBrowserTab(_ scene:Snapshot) -> Bool
    func tabs(in scene: Snapshot) async -> BrowserTabRoster?
}

extension BrowserTabRouting {
    package func isEmptyBrowserTab(_ scene:Snapshot) -> Bool { false }
    package func tabs(in scene: Snapshot) async -> BrowserTabRoster? { nil }
}

extension BrowserSearch.Browser {
    static func exactName(_ name: String) -> Self? {
        switch name.normalized {
        case "浏览器", "默认浏览器", "browser": .system
        case "safari", "safari浏览器", "苹果浏览器": .safari
        case "chrome", "googlechrome", "谷歌浏览器": .chrome
        case "edge", "微软浏览器": .edge
        case "firefox", "火狐", "火狐浏览器": .firefox
        default: nil
        }
    }
}

/// Narrow, single-tool grammar for an already admitted utterance. It never
/// reads previous query text, URLs, page content or an unconfirmed draft.
/// A nil browser means the user left the location implicit.
struct BrowserClause {
    let browser: BrowserSearch.Browser?
    let genericBrowser: Bool
    let query: String
    private static let lookup = SpeechIndex([(true, ["搜索","搜一搜","搜"])])

    // Only a complete browser scope and a literal query are eligible.
    // A site, field, or additional instruction needs the whole screen.
    private static func search(_ raw: String) -> (scope: String?, value: String)? {
        let body = SpokenContinuation.commandBody(raw[...])
        guard let start = body.firstIndex(of:"搜"),
              let verb = lookup.match(body[start...]) else { return nil }
        var term = body[verb.word.endIndex...]
        if term.hasPrefix("一下") { term = term.dropFirst(2) }
        let value = String(term).trimmed
        if start == body.startIndex { return (nil,value) }
        let prefix = String(body[..<start])
        let boundary = SpeechSyntax(prefix).firstLink ?? prefix.endIndex
        let suffix = prefix[boundary...]
        if !suffix.isEmpty {
            guard let link = SpeechLexicon.link.match(suffix),
                  SpokenContinuation.commandBody(suffix[link.word.endIndex...]).isEmpty else { return nil }
        }
        let head = LiveRevision.rawHead(prefix[..<boundary])
        if let browser = opening(head) { return (browser,value) }
        var name = head
        if let lead = ["使用","用","在"].first(where:name.hasPrefix) {
            name = String(name.dropFirst(lead.count)).trimmed
        }
        if let tail = name.last, "里中上吧后".contains(tail) {
            name = String(name.dropLast()).trimmed
        }
        if let browser = opening(name) { return (browser,value) }
        guard BrowserSearch.Browser.exactName(name) != nil else { return nil }
        return (name,value)
    }

    /// A terminal app-only request has no visual target, even if the live
    /// model also supplied screen context. No query can be inferred here.
    static func opening(_ raw: String) -> String? {
        LiveOpening.exact(raw) { BrowserSearch.Browser.exactName($0) != nil }?.name
    }

    init?(_ raw: String) {
        guard (3...180).contains(raw.count), SpokenSubject(raw)?.location == nil, !raw.contains(where:\.isNewline),
              !Boundary.sensitive(raw), !LocalIntent.isAsideOrRefusal(raw) else { return nil }
        let text = raw.trimmingCharacters(in:CharacterSet(charactersIn:"。！! \t"))
        guard let match = Self.search(text) else { return nil }
        browser = match.scope.flatMap(BrowserSearch.Browser.exactName)
        genericBrowser = match.scope == nil || match.scope?.normalized == "浏览器"
        let term = match.value.unquoted
        let key = term.normalized
        guard !key.isEmpty, term.count <= 96, !ScreenReference.isPosition(term),
              !["一下","一","一搜","索","按钮","框","栏","它","他","她","这个","那个","结果","内容","页面","关键词"].contains(key),
              !key.hasAny(["然后","并且","之后","再帮","顺便","接着","同时","改成","改为","换成","不对","取消","不要","别",
                           "打开","点击","点开","选中","输入","上传","发送","删除","提交","付款","搜索","查找","再搜","再点",
                           "刚才","之前","上次","屏幕","这里","那里","当前","剪贴板","第一个","最后一个","我的",
                           "按钮","搜索框","密码","口令","密钥","验证码","链接","说的","顺带","并打开","再开","再去","再进","再选","再按","并点","并选","再访问","再播放","上面","下面","这个","那个","一下子","快一点","快点","可以吗","好吗"]),
              !["吗","呢","吧","呀","一下","的时候","再","然后"].contains(where:key.hasSuffix),
              term.first.map({ $0.isLetter || $0.isNumber }) == true,
              term.allSatisfy({ $0.isLetter || $0.isNumber || " +#._-".contains($0) }) else { return nil }
        query = term
    }

    /// The foreground application has already changed. Only a freshly
    /// admitted, complete search can follow an activation receipt. Never
    /// extract a tail from arbitrary history, an edit, or a partial send.
    static func followingActivation(_ trip: Trip, provider: BrowserSearch.Provider) -> (words:String, browser:BrowserSearch.Browser)? {
        guard trip.mode == .automatic, !trip.rehearsal, !trip.inspectionOnly,
              !trip.planFirst, trip.steps.last?.delivery == .desktop,
              trip.steps.filter({ $0.delivery == .desktop }).count == 1,
              trip.steps.allSatisfy({ $0.delivery == .desktop || $0.delivery == .observation }) else { return nil }
        let clauses = trip.goal.components(separatedBy:LiveRevision.additionSeparator)
        guard clauses.count == 2, let name = opening(clauses[0]),
              let browser = BrowserSearch.Browser.exactName(name),
              let next = BrowserClause(clauses[1]), next.genericBrowser || next.browser == browser,
              next.acceptsWebQuery(provider) else { return nil }
        return (clauses[1].trimmed,browser)
    }

    /// A repeat can confirm a pending query, never select a different provider,
    /// browser or search scope. Only compare against an already parsed query.
    enum Echo { case same, growing, unrelated }

    /// A separate Live turn may contain only the object of a previously
    /// admitted search. Keep the actual spelling for the final admission check.
    static func completingSearch(_ raw:String, provider:BrowserSearch.Provider) -> String? {
        guard let term = possibleSearchValue(raw),
              let joined = SpokenContinuation.joined("搜索一下 ",term),
              let clause = BrowserClause(joined), clause.query == term, clause.acceptsWebQuery(provider)
        else { return nil }
        return joined
    }

    // Lexical shape only. Scheduling a quiet check must not presume that
    // the browser is still focused, or confer permission to submit.
    static func possibleSearchValue(_ raw:String) -> String? {
        let term = raw.trimmed.trimmingCharacters(in:CharacterSet(charactersIn:"，,。！! "))
        guard (1...96).contains(term.count), SpeechAct(term) == .request,
              !LiveRevision.hasFollowup(term), !LiveRevision.isCorrection(term),
              !SpokenContinuation.preamble(term), !SpokenContinuation.needsObject(term),
              !PlanningFocus.urgency(term), !term.hasAny(SpeechLexicon.commands + SpeechLexicon.brakes),
              !term.hasAny(["为什么","为啥","怎么","干嘛","你在","不用","算了","不搜","等等","已经","改为","如果","比如","重新","还没","不要","能不能"]),
              !["好","嗯","对","是的","没错","继续","一下","好的","okay","ok"].contains(term.normalized)
        else { return nil }
        return term
    }

    func echo(_ raw: String) -> Echo {
        let value = raw.trimmingCharacters(in: CharacterSet(charactersIn: "，,。！! \t"))
        guard !value.isEmpty, value.count <= 150, !value.contains(where:\.isNewline),
              !value.hasAny(["再搜","再查","重新","再来","另外","重搜","换成","不要","别搜","不是"]),
              !LiveRevision.literal(value), !ConversationCue.hasReplacement(value),
              let request = Self.search(value), request.scope == nil else { return .unrelated }
        let word = request.value
        if word == query { return .same }
        if word.count == query.count + 1, word.hasPrefix(query),
           let end = word.last, "啊呀吧嘛".contains(end) { return .same }
        if query.hasPrefix(word) { return .growing }
        return .unrelated
    }

    struct Restatement {
        let original: String
        let clause: BrowserClause
        let partial: Bool
    }

    /// Split only at actual transcript boundaries. The first complete clause
    /// owns the literal spelling; later words must each account for themselves.
    static func restatement(_ raw: String) -> Restatement? {
        let edges = CharacterSet(charactersIn: "，,。！! \t")
        guard raw.count <= 500, !raw.contains(where:\.isNewline),
              !raw.hasAny(["?","？","“","”","\"","「","」","‘","’","假设","比如","如果","例如"]),
              !LiveRevision.literal(raw), !Boundary.sensitive(raw),
              !LocalIntent.isAsideOrRefusal(raw), !ConversationCue.hasReplacement(raw)
        else { return nil }
        let body = raw.trimmingCharacters(in:edges)
        if let clause = BrowserClause(body) {
            return Restatement(original:body,clause:clause,partial:false)
        }
        let parts = body.components(separatedBy:CharacterSet(charactersIn:"，,。！!"))
            .map(\.trimmed).filter { !$0.isEmpty }
        guard (2...12).contains(parts.count) else { return nil }
        for i in 1..<parts.count {
            let head = parts.prefix(i).joined(separator:",")
            guard let clause = BrowserClause(head) else { continue }
            var repeated = false
            for j in i..<parts.count {
                let part = parts[j]
                if ["对","对的","没错","是的","嗯","好的"].contains(part) || PlanningFocus.urgency(part) {
                    continue
                }
                switch clause.echo(part) {
                case .same: repeated = true
                case .growing where j == parts.count - 1:
                    return Restatement(original:head,clause:clause,partial:true)
                default: return nil
                }
            }
            // A filler by itself after a comma might still be the start
            // of a different instruction. It is never a second authorization.
            guard repeated || body.hasAny(["。","！","!"]) else {
                return Restatement(original:head,clause:clause,partial:true)
            }
            return Restatement(original:head,clause:clause,partial:false)
        }
        return nil
    }

    func request(using previous: BrowserSearch.Browser?, provider: BrowserSearch.Provider) -> BrowserSearch? {
        guard let browser = (genericBrowser ? previous : nil) ?? browser ?? previous else { return nil }
        return try? BrowserSearch(query:query, browser:browser, provider:provider)
    }

    /// Live and typed searches must agree on the boundary of the query.
    /// A second action, a page-scoped field or a correction still needs the
    /// planner. Never send that extra speech as part of a provider query.
    func acceptsWebQuery(_ provider: BrowserSearch.Provider) -> Bool {
        let term = query.normalized
        return !term.hasAny(["站内", "页内", "网页里", "网页中", "页面中", "应用里", "里面", "搜索栏",
                             "并把", "并将", "并在", "并找", "再把", "再将", "再在", "再找", "再看",
                             "帮我", "帮忙", "找到", "选择", "标记", "圈出", "切换", "改一下", "还是算了",
                             "新标签", "标签页", "当前页", "新窗口", "原页面", "地址栏"]) &&
            !BrowserSearch.Provider.allCases.contains(where: { $0 != provider && $0.named(in:term) })
    }
}
