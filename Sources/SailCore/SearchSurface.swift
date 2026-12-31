import Foundation

/// Distinguish where a search belongs separately from the spelling of
/// the query. In particular, bare "search" is not a choice of address bar.
enum SearchSurface {
    case web, site, page, workspace, unspecified

    // A bare follow-up lookup inherits a page only from verified
    // navigation. Explicit browser/provider choices retain their scope.
    static func unqualified(_ words:String) -> Bool {
        guard let clause = BrowserClause(words), clause.browser == nil,
              let subject = SpokenSubject.inRequest(words), subject.isLookup,
              subject.location == nil, subject.value == clause.query else { return false }
        return !BrowserSearch.Provider.allCases.contains { $0.named(in:clause.query.normalized) }
    }

    struct Page: Sendable {
        let screen:UInt32
        let focus:Focus
        let title:Int
        init?(_ scene:Snapshot) {
            guard BrowserNavigation.supports(scene.focus.bundle), !scene.focus.secure,
                  scene.focus.window != 0, scene.focus.process > 0, let id = scene.browserTitleID else { return nil }
            screen = scene.monitor.id
            focus = scene.focus
            title = id
        }
        func excludes(_ action:SailAction) -> Bool {
            switch action {
            case .visit, .launch: return true
            case .key(let key): return key.description == BrowserNavigation.newWindow.shortcut
            default: return false
            }
        }
        func matches(_ scene:Snapshot) -> Bool {
            screen == scene.monitor.id && !scene.focus.secure &&
                focus.sameWindow(as:scene.focus) && title == scene.browserTitleID
        }
    }
    init(_ goal:String) {
        let spelling = SpokenSubject.scopedInput(goal)
        let text = spelling.normalized
        self = .unspecified
        guard !LiveRevision.literal(text), !Boundary.sensitive(text),
              text.hasAny(["搜","查找","检索","查一下","search","find"]) else { return }
        if let query = SpokenSubject.inRequest(spelling), query.isLookup, let place = query.location?.normalized {
            if place.hasAny(["文件夹","文档","表格","工作簿","工作表","目录","文本","当前文件","本地磁盘"]) { self = .workspace }
            else if place.hasAny(["本页","当前页","网页内","页内","网页中"]), query.scope.hasSuffix("查找") { self = .page }
            else if place.hasAny(["地址栏","浏览器","全网","搜索引擎"]) { self = .web }
            else { self = .site }
            return
        }
        if text.hasAny(["页内查找","页内搜","在本页查找","在当前页面查找","在当前页查找","在网页中查找","findinpage"]) {
            self = .page
        } else if text.hasAny(["地址栏","网址栏","浏览器里","浏览器中","浏览器搜","全网搜","上网搜","搜索引擎","网上搜"]) {
            self = .web
        } else if text.hasAny(["站内","网站里","网站中","页面里","站里","站中","在这里搜","在这搜","这个网站"]) ||
                    text.range(of:#"(?:在|进入).{1,20}(?:里|里面|上|中)(?:去|再|面|帮我|给我|直接){0,3}(?:搜|检索)"#,options:.regularExpression) != nil {
            self = .site
        } else if BrowserClause(text) != nil { self = .web }
    }
    func excludes(_ action:SailAction) -> Bool {
        guard self == .page || self == .site || self == .workspace else { return false }
        switch action {
        case .key(let chord): return chord.focusesBrowserAddress || (self == .site && chord.description == "command+f")
        case .webSearch: return true
        case .visit: return self == .page || self == .workspace
        default: return false
        }
    }
}

extension ViewRequirement {
    static func afterSubmission(_ goal:String,action:SailAction) -> Self? {
        let part = RequestContinuity.latest(goal)
        guard !LiveRevision.literal(part), !Boundary.sensitive(part),
              let split = part.range(of:#"(?:然后|接着|之后|并且|再帮我|(?=再圈|再找|再看|并圈|并标))"#,options:[.regularExpression,.backwards]),
              !split.isEmpty || split.lowerBound > part.startIndex else { return nil }
        let earlier = String(part[..<split.lowerBound])
        switch action {
        case .webSearch,.visit: break
        case .key(let key) where key.description == "return" && earlier.hasAny(["搜","查找","检索"]): break
        case .click(_, .single) where earlier.hasAny(["点开","打开","进入"]) && !earlier.contains("搜"): break
        default: return nil
        }
        return Self(String(part[split.upperBound...]))
    }
}
