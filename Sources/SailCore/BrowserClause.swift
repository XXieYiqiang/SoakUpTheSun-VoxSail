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
}

extension BrowserTabRouting {
    package func isEmptyBrowserTab(_ scene:Snapshot) -> Bool { false }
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
    private static let preface = #"(?:ok|好的?|请|麻烦|你|帮我|帮忙|给我|先|现在|直接|赶紧|快点|去|[,，]|\s){0,14}"#
    private static let link = #"(?:然后再?|并且|接着|接下来|顺便|再|并|之后)"#
    private static let name = #"\s*(?:一下|一个)?\s*(默认浏览器|浏览器|Safari(?:浏览器)?|苹果浏览器|Google\s*Chrome|Chrome|谷歌浏览器|Edge|微软浏览器|Firefox|火狐(?:浏览器)?)"#
    private static let launch = #"(?:打开|启动|切换到|切到)"#
    private static let scope = #"(?:打开|启动|切换到|切到|用|使用|在)?"# + name + #"\s*(?:里|中|上|吧|后)?\s*[,，。]?\s*"#
    private static let search = #"(?:搜索|搜一搜|搜)(?:一下)?\s*([^\n]{1,100})"#

    /// A terminal app-only request has no visual target, even if the live
    /// model also supplied screen context. No query can be inferred here.
    static func opening(_ raw: String) -> String? {
        guard (3...100).contains(raw.count), !raw.contains(where:\.isNewline),
              !LocalIntent.isAsideOrRefusal(raw),
              let match = raw.captures(preface + launch + name + #"\s*(?:吧|呀|啊)?[。！! \t]*"#),
              BrowserSearch.Browser.exactName(match[1]) != nil else { return nil }
        return match[1].trimmed
    }

    init?(_ raw: String) {
        guard (3...180).contains(raw.count), !raw.contains(where:\.isNewline),
              !Boundary.sensitive(raw), !LocalIntent.isAsideOrRefusal(raw) else { return nil }
        let text = raw.trimmingCharacters(in:CharacterSet(charactersIn:"。！! \t"))
        let tail = Self.link + "?" + Self.preface + Self.search
        let value: String
        if let m = text.captures(Self.preface + Self.scope + tail),
           let browser = BrowserSearch.Browser.exactName(m[1]) {
            self.browser = browser
            genericBrowser = m[1].normalized == "浏览器"
            value = m[2]
        } else if let m = text.captures(tail) ?? text.captures(Self.preface + Self.link + Self.preface + Self.search) {
            browser = nil
            genericBrowser = true
            value = m[1]
        } else { return nil }
        let term = value.trimmed.unquoted
        let key = term.normalized
        guard !key.isEmpty, term.count <= 96, !ScreenReference.isPosition(term),
              !["一下","一","一搜","索","按钮","框","栏","它","他","她","这个","那个","结果","内容","页面","关键词"].contains(key),
              !key.hasAny(["然后","并且","之后","再帮","顺便","接着","同时","改成","改为","换成","不对","取消","不要","别",
                           "打开","点击","点开","选中","输入","上传","发送","删除","提交","付款","搜索","查找","再搜","再点",
                           "刚才","之前","上次","屏幕","这里","那里","当前","剪贴板","第一个","最后一个","我的",
                           "按钮","搜索框","密码","口令","密钥","验证码","链接","说的","顺带","并打开","再开","再去","再进","再选","再按","并点","并选","再访问","再播放","上面","下面","这个","那个","一下子","快一点","快点","可以吗","好吗"]),
              !["吗","呢","吧","呀","一下","的时候","再","然后"].contains(where:key.hasSuffix),
              term.captures(#"[\p{L}\p{N}][\p{L}\p{N} +#._-]{0,95}"#) != nil else { return nil }
        query = term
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
