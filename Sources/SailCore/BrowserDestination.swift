import Foundation

extension Chord {
    var focusesBrowserAddress: Bool {
        description == BrowserNavigation.address.shortcut || description == BrowserNavigation.newTab.shortcut
    }
}

extension PlanItem {
    /// A planner may choose an address-bar shortcut instead of a structured
    /// query. Keep the user's page even for streamed and legacy key sequences.
    /// Explicit tab choices, edits and in-site searches keep their own scope.
    @MainActor mutating func routeBrowserInput(goal:String, in scene:Snapshot, on browser:any BrowserTabRouting,
                                               after previous:SailAction?, preparing:Bool) throws {
        guard !verifySearchTab, BrowserNavigation.supports(scene.focus.bundle), !scene.focus.isDesktop, !scene.focus.secure,
              scene.focus.window != 0, !requiresNativePress else { return }
        switch action {
        case .click(_, .single):
            let text = goal.normalized
            reuseLinkTab = text.hasAny(["打开","点开","进入","前往","访问","进去","open","链接","搜索结果"]) &&
                !text.hasAny(["新标签","新建","新窗口","另开","重新打开","再开","再打开","刷新","下载","另存","复本","副本","newtab","newwindow"])
        case .key(let chord) where chord.focusesBrowserAddress:
            let text = goal.normalized
            let keep = text.hasAny(["保留","不要覆盖","别覆盖","不要替换","别替换","不要关","别关","另开","新开","新建标签","新标签"])
            guard !preparing, text.hasAny(["搜","浏览器查找","网上查","上网查","网页查","search"]),
                  !text.hasAny(["不要新","不用新","别新","不要另","别另","原地","站内","页内","页面里","网站里",
                                "快捷键","command+","cmd+","⌘"]),
                  keep || !text.hasAny(["当前页","当前标签","当前的标签","当前网页","这个标签","本页","原标签","原网页",
                                "当前窗口","这个页面","这个网页","就在这里","站内","页内","页面里","网站里",
                                "覆盖","替换网址","地址栏","thispage","thistab","currenttab"]) else { return }
            if case .key(let prior) = previous, prior.description == BrowserNavigation.newTab.shortcut ||
                prior.description == BrowserNavigation.newWindow.shortcut { return }
            if chord.description == BrowserNavigation.newTab.shortcut {
                if text.hasAny(["新建","新开","另开","新标签","另一个","newtab"]) { return }
                if browser.isEmptyBrowserTab(scene) {
                    action = .key(try Chord(BrowserNavigation.address.shortcut))
                    browserNavigation = .address
                } else { verifySearchTab = true }
            } else if !browser.isEmptyBrowserTab(scene) {
                action = .key(try Chord(BrowserNavigation.newTab.shortcut))
                browserNavigation = .newTab
                verifySearchTab = true
            }
        default: break
        }
    }
}

/// A URL the user already requested, or the URL of a link under a verified
/// click. Never construct one by guessing a domain from a page title.
package struct BrowserDestination: Sendable {
    package let url: URL
    private let search: BrowserSearch?
    package var isDirectVisit:Bool { search == nil }

    package init(search: BrowserSearch, locale:Locale? = nil) throws {
        let address = try search.destination()
        // Give the provider one explicit market at the first navigation.
        // Never forward a browser redirect or change the selected provider.
        if search.provider == .bing, let locale,
           let language = locale.language.languageCode?.identifier,
           let region = locale.region?.identifier, region.count == 2,
           var parts = URLComponents(url:address,resolvingAgainstBaseURL:false) {
            let script = locale.language.script?.identifier
            let display = [language,script].compactMap { $0 }.joined(separator:"-")
            let market = [language,region].joined(separator:"-")
            // Keep the original percent-encoding, in particular a literal +.
            var options = URLComponents()
            options.queryItems = [URLQueryItem(name:"setmkt",value:market),URLQueryItem(name:"setlang",value:display)]
            if let encoded = options.percentEncodedQuery, let original = parts.percentEncodedQuery {
                parts.percentEncodedQuery = original + "&" + encoded
            }
            url = parts.url ?? address
        } else { url = address }
        self.search = search
    }

    package init?(page: URL) {
        guard Self.components(page) != nil else { return nil }
        url = page
        search = nil
    }

    private static func components(_ url:URL) -> URLComponents? {
        guard url.absoluteString.utf8.count <= 4096,
              let parts = URLComponents(url:url,resolvingAgainstBaseURL:false),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443
        else { return nil }
        return parts
    }

    private static func path(_ parts: URLComponents) -> String {
        parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
    }

    /// Compare the complete resource for links. Only a provider-generated
    /// search may ignore known attribution parameters. Filters, verticals,
    /// pagination, duplicate queries and a literal '+' all matter.
    package func matches(_ page:URL) -> Bool {
        guard let a = Self.components(url), var b = Self.components(page),
              a.host?.lowercased() == b.host?.lowercased(), Self.path(a) == Self.path(b),
              a.percentEncodedFragment == b.percentEncodedFragment else { return false }
        guard let search else { return a.percentEncodedQuery == b.percentEncodedQuery }
        b.percentEncodedQuery = b.percentEncodedQuery?.replacingOccurrences(of:"+",with:"%20")
        let key = search.provider.location.key
        let attribution: Set<String>
        switch search.provider {
        case .bing: attribution = ["form","qs","sp","pq","sc","cvid","ghsh","ghacc","ghpl","sk","pc"]
        case .google: attribution = ["source","sourceid","client","ie","oe","oq","sclient","gs_lcrp","ved","ei"]
        case .baidu: attribution = ["tn","ie","rsv_pq","rsv_t","rsv_spt","rsv_bp","rsv_idx","rsv_enter","oq"]
        case .duckduckgo: attribution = ["t","atb"]
        }
        guard let items = b.queryItems, items.count < 64 else { return false }
        let query = items.filter { $0.name == key }
        let options = items.filter { $0.name != key && !attribution.contains($0.name.lowercased()) }
        let expected = a.queryItems?.filter { $0.name != key } ?? []
        return query.count == 1 && query.first?.value == search.query &&
            Set(options.map(\.name)).count == options.count && options.allSatisfy(expected.contains)
    }

    package enum Landing:Sendable { case results, redirectLoop, pending }

    // An OS launch receipt does not prove that a results page loaded.
    // URL and title are transient native evidence, not instructions.
    package func landing(document:URL?, title:String?, bundle:String) -> Landing {
        guard let search else { return .pending }
        if let document {
            guard let parts = Self.components(document), parts.host?.lowercased() == url.host?.lowercased()
            else { return .pending }
            var decoded = parts
            decoded.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of:"+",with:"%20")
            guard let items = decoded.queryItems else { return .pending }
            let key = search.provider.location.key
            guard items.filter({ $0.name == key }).map(\.value) == [search.query] else { return .pending }
            // Repeated identical parameters on a redirected resource are
            // evidence of a loop, never a reason to issue a second search.
            if Self.path(parts) != search.provider.location.path,
               Dictionary(grouping:items.filter { $0.name != key },by:{ $0 }).values.contains(where:{ $0.count >= 3 }) {
                return .redirectLoop
            }
            guard Self.path(parts) == search.provider.location.path else { return .pending }
        }
        guard let title, matchesTitle(title,bundle:bundle) else { return .pending }
        return .results
    }

    // Only native tab-bar labels, never OCR or a page-supplied link label.
    // A real URL, when present, always has priority over a matching title.
    package func matchesTitle(_ title: String, bundle:String) -> Bool {
        guard let search, title.utf8.count <= 640 else { return false }
        let suffixes: [String]
        switch search.provider {
        case .bing:
            suffixes = [" - Bing", " - Bing 搜索", " - 必应", " - Search - Bing"] +
                (bundle.lowercased() == "com.microsoft.edgemac" ? [" - 搜索"," - Search"] : [])
        case .google: suffixes = [" - Google 搜索"," - Google Search"]
        case .baidu: suffixes = ["_百度搜索"," - 百度搜索"]
        case .duckduckgo: suffixes = [" at DuckDuckGo"," - DuckDuckGo"]
        }
        let value = title.trimmingCharacters(in:.whitespacesAndNewlines)
        return suffixes.contains { value == search.query + $0 }
    }

    package struct Tab: Sendable {
        package let selected: Bool
        package let url: URL?
        package let title: String?
        package init(selected:Bool, url:URL?, title:String?) {
            self.selected = selected
            self.url = url
            self.title = title
        }
    }

    package enum Match: Equatable {
        case current, select(Int), absent
    }

    package func match(_ tabs:[Tab], document:URL?, bundle:String) -> Match {
        if let document, matches(document) { return .current }
        var exact = [Int](), titles = [Int]()
        for (index,tab) in tabs.enumerated() {
            if let page = tab.selected ? document ?? tab.url : tab.url {
                if matches(page) {
                    if tab.selected { return .current }
                    exact.append(index)
                }
            } else if let title = tab.title, matchesTitle(title,bundle:bundle) {
                titles.append(index)
            }
        }
        if let index = exact.first { return .select(index) }
        guard titles.count == 1, let index = titles.first else { return .absent }
        return tabs[index].selected ? .current : .select(index)
    }
}

extension BrowserSearch.Browser {
    package static func identified(by bundle:String) -> Self? {
        switch bundle.lowercased() {
        case "com.apple.safari": return .safari
        case "com.google.chrome": return .chrome
        case "com.microsoft.edgemac": return .edge
        case "org.mozilla.firefox": return .firefox
        default: return nil
        }
    }
}
