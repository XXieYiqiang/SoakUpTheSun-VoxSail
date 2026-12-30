import Foundation

/// A whole, admitted request that can be fulfilled by one native operation.
/// The recognizer can only choose an existing capability. It cannot construct
/// arbitrary keys, URLs or text to paste into a window.
package struct LiveCommand {
    package enum State { case unavailable, listening, revising, separated, ready }
    let instruction: Instruction
    let requiredBrowser: BrowserSearch.Browser?
    private(set) var completedSearchClause: String? = nil

    /// Permit a complete leading query with an independently actionable
    /// second clause. The admission still belongs to the entire utterance.
    @MainActor static func opening(_ words:String, in window:BrowserChecking,
                                   previous:BrowserSearch.Browser?, provider:BrowserSearch.Provider,
                                   afterOpening:Bool) -> Self? {
        if let single = resolve(words,in:window,previous:previous,provider:provider,afterOpening:afterOpening) {
            return single
        }
        guard window is any BrowserTabRouting, words.count <= 500, !LiveRevision.literal(words),
              let first = LiveRevision.separatedStep(in:words),
              case .added(let tail) = LiveRevision.compare(words,after:first),
              !LiveRevision.isCorrection(tail), !ConversationCue.hasReplacement(tail),
              !tail.hasAny(["改成","改为","换成","换为","不对","不用","别","不要","如果","假如","还是","或者"]),
              !tail.hasAny(["?","？","在哪","怎么","能不能","可不可以","是不是","有没有","为什么"]),
              !["吗","么","呢"].contains(where:tail.normalized.hasSuffix),
              var cmd = resolve(first,in:window,previous:previous,provider:provider,afterOpening:afterOpening),
              case .direct(let item) = cmd.instruction, case .webSearch = item.action else { return nil }
        let more = SpeechDecision.Reading(tail,context:.init())
        guard more.meaning == .request, more.canRevisit, !more.refining else { return nil }
        cmd.completedSearchClause = first
        return cmd
    }

    private static let tabs: [String:BrowserNavigation] = [
        "新建标签页": .newTab, "打开新标签页": .newTab, "新建一个标签页": .newTab,
        "下一个标签页": .next, "切换到下一个标签页": .next, "切到下一个标签页": .next,
        "上一个标签页": .previous, "切换到上一个标签页": .previous, "切到上一个标签页": .previous,
        "聚焦地址栏": .address, "选中地址栏": .address, "打开地址栏": .address,
        "打开页内查找": .find, "打开页面查找": .find
    ]

    static func navigation(_ words: String) -> BrowserNavigation? {
        guard (2...128).contains(words.count), !words.contains(where:\.isNewline),
              !words.hasAny(["？","?","不要","别","如果","假设","例如","比如","能不能","还是","或者"]),
              !LiveRevision.literal(words), !Boundary.sensitive(words) else { return nil }
        if let command = standalone(words), let operation = tabs[command.normalized] { return operation }
        // Both sides have to be exhausted. Never infer a tab from "打开…",
        // drop the query after it, or treat a site's search field as ⌘L.
        let phrase = SpokenContinuation.afterLead(words)
        guard let row = phrase.captures(#"(?:在(?:这个|当前的?|本)(?:页面|网页|浏览器|窗口)(?:里边|里面|里|中|上)?(?:吧|呀)?[,，]?)?(?:请你|请|你|帮我|给我){0,3}([^，,；;。]{3,16}?)(?:吧|呀|啊)?"#)
        else { return nil }
        let action = row[1]
        if let operation = tabs[action] { return operation }
        if action.captures(#"(?:新建|新开|创建)(?:一个|个)?(?:新的?)?标签页|打开(?:一个|个)?新的?标签页"#) != nil {
            return .newTab
        }
        return nil
    }

    private static func standalone(_ words: String) -> String? {
        words.captures(#"(?:请|麻烦|帮我|请帮我|麻烦帮我)?\s*([^，,。！!、；;]+?)(?:吧)?[。！! ]*"#)?[1]
    }

    /// An ordinary app launch can merely reactivate an existing window.
    /// Only an explicit, fully scoped request can instead create a window.
    /// A generic browser means the current one, never a named alternative.
    private static func windowRequest(_ words:String) -> BrowserSearch.Browser? {
        guard !LiveRevision.literal(words), !words.hasAny(["别","取消","不要","不用","还是","或者","默认"]),
              let parts = SpokenContinuation.afterLead(words).captures(
                #"(?:新开|新建|创建|开一个新|打开一个新|打开新)(?:一个|个)?(?:新的?|的)?([a-z\p{Han}]{2,20}?)(?:的?窗口)?(?:吧|啊|呀)?"#)
        else { return nil }
        return BrowserSearch.Browser.exactName(parts[1])
    }

    // Only native, fully specified navigation has no payload left to grow.
    // Ask this both when reserving a step and immediately before sending it.
    func canDispatch(_ state: State, unresolved: Bool) -> Bool {
        switch state {
        case .unavailable, .revising: return false
        case .ready: return !unresolved
        case .listening where unresolved: return false
        case .listening, .separated:
            guard case .direct(let step) = instruction else { return false }
            switch step.action {
            case .webSearch: return completedSearchClause != nil && !unresolved
            case .scroll: return true
            case .key:
                guard let operation = step.browserNavigation else { return false }
                // "新开一个浏览器" can still grow into "浏览器标签页".
                if operation == .newWindow { return state == .separated }
                return [.address, .find, .previous, .next, .newTab].contains(operation)
            default: return false
            }
        }
    }

    @MainActor
    static func resolve(_ words: String, in window: BrowserChecking, previous: BrowserSearch.Browser?,
                        provider: BrowserSearch.Provider, afterOpening: Bool) -> Self? {
        guard (2...180).contains(words.count), !words.contains(where: \.isNewline),
              !Boundary.sensitive(words), !LocalIntent.isAsideOrRefusal(words),
              !ConversationCue.hasReplacement(words), !words.hasAny(["如果", "比如", "例如", "假设", "能不能", "?", "？"])
        else { return nil }

        if let clause = BrowserClause(words) {
            // Only the configured provider may receive a literal query.
            // Preserve page scope, quoted text and further instructions for
            // the visual planner, even when a browser was just launched.
            guard clause.acceptsWebQuery(provider) else { return nil }
            let inherited = previous.flatMap { window.browserIsFrontmost($0) ? $0 : nil }
            if afterOpening, inherited == nil || (!clause.genericBrowser && clause.browser != inherited) { return nil }
            let desktop = clause.browser == nil && previous == nil && window.desktopLaunchNames?.contains("浏览器") == true
            let visible: BrowserSearch.Browser?
            if previous == nil, clause.genericBrowser, !desktop, !afterOpening,
               let front = (window as? any BrowserTabRouting)?.frontSearchBrowser, window.browserIsFrontmost(front) {
                visible = front
            } else { visible = nil }
            let implied: BrowserSearch.Browser? = desktop ? .system : inherited ?? visible
            guard let request = clause.request(using:implied,provider:provider),
                  let instruction = LocalIntent.search(request).instruction else { return nil }
            return Self(instruction:instruction, requiredBrowser:clause.genericBrowser || afterOpening ? inherited ?? visible : nil)
        }
        guard !afterOpening else { return nil }
        let target = windowRequest(words)
        if let operation = target == nil ? navigation(words) : .newWindow,
           let key = try? Chord(operation.shortcut) {
            let browser:BrowserSearch.Browser
            if let target, target != .system {
                guard window.browserIsFrontmost(target) else { return nil }
                browser = target
            } else {
                guard let current = BrowserSearch.Browser.allCases.first(where: { window.browserIsFrontmost($0) })
                else { return nil }
                browser = current
            }
            var step = PlanItem(.key(key))
            step.browserNavigation = operation
            return Self(instruction:.direct(step), requiredBrowser:browser)
        }
        guard let command = standalone(words), command.hasAny(["滚", "滑", "翻", "scroll"]),
              let steps = try? Commands.parse(command), steps.count == 1,
              case .direct(let step) = steps[0], case .scroll(let lines,nil) = step.action,
              (1...100).contains(abs(lines)), window.desktopLaunchNames == nil else { return nil }
        return Self(instruction:steps[0], requiredBrowser:nil)
    }
}
