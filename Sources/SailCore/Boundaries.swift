import Foundation

public enum ActionDecision: Sendable, Equatable {
    case allow
    case explain
    case approve(String)
    case block(String)
}

public struct Boundary: Sendable {
    public var reserved: Set<Chord>
    public init(reserved: Set<Chord> = []) { self.reserved = reserved }
    public static let privileged = [
        "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "com.apple.scripteditor2", "com.apple.automator", "com.apple.shortcuts", "com.apple.securityagent",
        "com.apple.loginwindow",
        "com.apple.keychainaccess", "com.apple.passwords", "com.apple.systempreferences", "com.apple.tips.security",
        "com.1password.", "com.agilebits.", "com.bitwarden.", "com.apple.authkit", "com.apple.authorizationhost",
        "com.apple.coreauthui", "com.apple.localAuthentication".lowercased(), "com.microsoft.vscode",
        "com.apple.dt.xcode",
    ]
    public static func restricted(_ bundle: String) -> Bool {
        let id = bundle.lowercased()
        return privileged.contains { id == $0 || id.hasPrefix($0 + ".") || ($0.hasSuffix(".") && id.hasPrefix($0)) }
    }
    public static func permitsAppName(_ name: String) -> Bool {
        let value = name.trimmed
        return (1...70).contains(value.count) && !ScreenReference.isPosition(value)
            && !value.contains(where: { $0.isNewline || $0.isASCII && $0.asciiValue! < 32 })
            && !value.hasAny(["/", "\\", ":", "..", "|", ";", "$", "<", ">"]) && !value.hasPrefix(".")
            && !value.hasPrefix("-")
            && !["terminal", "终端", "脚本编辑器", "scripteditor", "iterm", "iterm2", "钥匙串访问", "密码", "passwords", "osascript"]
                .contains(value.normalized)
    }

    public func validate(_ a: SailAction) throws {
        try Task.checkCancellation()
        if let p = a.point, !p.valid { throw SailError("目标超出了这块屏幕。") }
        switch a {
        case .key(let key), .hold(.combo(let key), _), .sustain(.combo(let key)):
            try validateKey(key)
        case .webSearch(let search):
            _ = try search.destination()
        case .launch(let name):
            guard Self.permitsAppName(name) else { throw SailError("只能按名称打开普通应用。") }
        case .drag(let start, let end):
            guard end.valid, start.distance(to: end) > 0.001 else { throw SailError("拖动的终点与起点无效。") }
        case .text(let text):
            guard (1...12000).contains(text.count),
                text.unicodeScalars.allSatisfy({ scalar in
                    scalar.value >= 32 && scalar.value != 127 || [9, 10, 13].contains(scalar.value)
                })
            else { throw SailError("输入的内容为空、过长或含有控制字符。") }
        case .modifiedClick(_, let mods):
            guard !mods.isEmpty, Set(mods).count == mods.count else { throw SailError("请检查点按时要使用的修饰键。") }
        case .hold(.button(.double, _), _), .sustain(.button(.double, _)): throw SailError("无法持续按住双击操作。")
        case .scroll(let amount, _):
            guard amount != 0, amount.magnitude <= 60 else { throw SailError("每次可以滚动 1 到 60 行。") }
        case .paint(let pins, _, _):
            guard (1...24).contains(pins.count), Set(pins.map(\.id)).count == pins.count,
                pins.allSatisfy({ pin in
                    pin.area.valid && pin.caption.count <= 500 && pin.path.count <= 100 && pin.path.allSatisfy(\.valid)
                        && pin.origin?.valid != false && (1...60).contains(pin.id.count)
                })
            else { throw SailError("标注位置、数量或名称不正确。") }
        case .zoom(let r):
            guard r.valid, min(r.w, r.h) >= 0.01 else { throw SailError("放大区域无效。") }
        case .pause(let ms):
            guard (0...60000).contains(ms) else { throw SailError("等待时间不能超过一分钟。") }
        case .awaitChange(let s):
            guard (1...600).contains(s) else { throw SailError("等候画面最多十分钟。") }
        case .display(let i), .inspectHistory(let i):
            guard (1...10000).contains(i) else { throw SailError("序号无效。") }
        case .compareHistory(let numbers):
            guard (1...PageHistory.comparisonWidth).contains(numbers.count), numbers.allSatisfy({ (1...10000).contains($0) }),
                Set(numbers).count == numbers.count
            else { throw SailError("请选择 1 到 \(PageHistory.comparisonWidth) 张不同的历史画面。") }
        case .recallMark(let id):
            guard (1...60).contains(id.count) else { throw SailError("标注编号无效。") }
        case .answer(let text), .ask(let text), .verifyIntent(let text), .handoff(let text):
            guard (1...5000).contains(text.trimmed.count) else { throw SailError("回答内容为空或过长。") }
        case .revise(.relocate(_, let p)) where !p.valid: throw SailError("新的标注位置超出屏幕。")
        default: break
        }
        if case .hold(_, let millis) = a, !(30...10000).contains(millis) {
            throw SailError("一次长按可持续 0.03 到 10 秒。")
        }
    }

    private func validateKey(_ key: Chord) throws {
        guard !reserved.contains(key) else { throw SailError("这个组合键由声帆保留，不能由助手按下。") }
        let forbidden: Set<String> = [
            "option+command+escape", "control+command+q", "control+command+space",
            "command+space", "shift+command+q", "option+shift+command+q", "shift+command+period",
        ]
        guard !forbidden.contains(key.description) else { throw SailError("请亲自操作此系统快捷键。") }
    }

    private static let sensitive = [
        "发送", "提交", "支付", "下单", "同意", "授权", "付款", "删除", "移除", "抹掉", "清空", "清除数据", "退出", "转账", "分享",
        "发布", "登录", "注销", "覆盖", "替换", "安装", "卸载", "购买", "订阅", "邀请", "确认", "允许", "共享", "永久", "格式化",
        "send", "pay", "transfer", "post", "submit", "allow", "authorize", "delete", "remove", "buy", "order",
        "publish", "share", "purchase",
        "install", "erase", "confirm", "replace", "log in", "sign in", "approve", "discard", "unsubscribe", "checkout",
        "save",
    ]
    // The list is fixed; speech revisions need to fold only the new text.
    private static let normalizedSensitive = sensitive.map(\.normalized)

    static func sensitive(_ value: String) -> Bool {
        let lower = value.normalized
        return normalizedSensitive.contains { lower.contains($0) }
    }

    public func decide(_ item: PlanItem, goal: String, on snapshot: Snapshot, mode: DriveMode) -> ActionDecision {
        let action = item.action
        if !action.changesDesktop { return .allow }
        if mode == .coach { return .explain }
        if case .visit(let site) = action {
            guard WebsiteVisit(goal) == site else { return .block("网址和输入的指令不一致。") }
            return .approve("在默认浏览器打开 " + site.host)
        }
        if case .webSearch(let query) = action { return .approve(query.review) }
        if case .launch = action {
            if item.needsPermission || mode == .review { return .approve("核对要打开的应用") }
            return .allow
        }
        if snapshot.focus.secure || Self.restricted(snapshot.focus.bundle) {
            return .block("前台是受保护的窗口或密码输入框。请亲自操作，离开该窗口后再继续。")
        }
        if case .text = action, snapshot.focus.textFocus == false {
            return .block("当前没有可编辑的输入焦点，未发送文字。请先选中输入框，或用引号标出正文并明确要点的按钮。")
        }
        if case .sustain = action { return .approve("允许在观察画面时继续按住？最多 8 秒。接管、停止或切换窗口会立即松开。") }
        var nearby = ""
        if let location = action.point {
            let radius = Patch(around: location, width: 0.115, height: 0.065)
            nearby = snapshot.words.filter { $0.area.contains(location) || radius.contains($0.area.center) }.map(\.text)
                .joined(separator: " ")
        }
        if item.needsPermission || [goal, item.reason, item.target ?? "", nearby].contains(where: Self.sensitive) {
            return .approve("这一步可能更改数据或对外提交，请核对目标")
        }
        switch action {
        case .key(let key):
            let safe = [
                "command+f", "command+n", "command+l", "command+t", "command+a", "command+c", "command+r",
                "up", "down", "right", "left", "tab", "pageup", "pagedown", "home", "end", "escape",
            ]
            if !safe.contains(key.description) { return .approve("核对按键和当前窗口") }
        case .text(let s) where s.contains(where: { $0.isNewline || $0 == "\t" }):
            return .approve("内容包括换行或制表符，可能触发提交或切换输入框")
        case .hold, .drag, .modifiedClick: return .approve("确认按住或拖动的目标")
        case .click:
            if nearby.isEmpty && item.target == nil { return .approve("这个位置没有可核对的文字") }
        default: break
        }
        return mode == .review ? .approve("确认后只执行当前一步") : .allow
    }

    /// The approval belongs to the old scene. Changes never transfer the approval to a new target.
    public func verify(_ item: PlanItem, proposed: Snapshot, current: Snapshot, automaticEntry: Bool = false) throws {
        try verify(item,proposed:proposed,current:current,automaticEntry:automaticEntry,rejected:{ _ in })
    }

    func verify(_ item: PlanItem, proposed: Snapshot, current: Snapshot, automaticEntry: Bool,
                reviewedEntry: (fields: DraftFields, input: SailAction?)? = nil,
                exactEntry: Bool = false,
                rejected:(String)->Void) throws {
        func refusal(_ reason:String, _ message:String) -> SailError {
            rejected(reason)
            return SailError(message)
        }
        try validate(item.action)
        if item.action.opensApplication { return }
        guard !current.focus.secure, !Self.restricted(current.focus.bundle) else { throw refusal("protected","请亲自处理受保护的输入区域。") }
        guard current.monitor == proposed.monitor && current.monitors == proposed.monitors else {
            throw refusal("display","显示器布局发生了变化，请重新定位。")
        }
        guard current.focus.sameWindow(as: proposed.focus) else { throw refusal("window","前台窗口已更换，本步已取消。") }
        if item.action == .manageWorkspace {
            guard automaticEntry, current.browserTitleID == proposed.browserTitleID,
                  current.windowBounds == proposed.windowBounds else {
                throw refusal("recipient","应用或窗口目标发生变化，未发出操作。")
            }
            return
        }
        if case .text = item.action,
            current.focus.textFocus == false || (proposed.focus.textFocus == true && current.focus.textFocus != true)
        {
            throw refusal("focus","焦点已离开输入框，没有发送文字。")
        }
        if let p = item.action.point {
            // The caller rules out held input. A control shortcut must
            // still resolve the AX role, label, geometry and enabled state
            // at delivery. Its driver never falls back to a raw click.
            if automaticEntry, proposed.browserTitleID != nil, current.browserTitleID != nil,
               current.browserTitleID != proposed.browserTitleID {
                throw refusal("page","浏览器页面已变化，未沿用旧位置。")
            }
            guard !current.changed(near: p, from: proposed) ||
                  (automaticEntry && (current.tracksForegroundPoint(item,from:proposed) ||
                    (item.requiresMenuPress && current.stableMenuTitle(item,from:proposed)))) else {
                throw refusal("targetPixels","目标附近已变化，未使用旧位置。")
            }
            if case .drag(_, let to) = item.action, current.changed(near: to, from: proposed) {
                throw refusal("dragEnd","拖动终点发生了变化。")
            }
        } else if current.focus.field != proposed.focus.field {
            throw refusal("focus","输入焦点已经改变，本步已取消。")
        } else if !current.acceptsInput(item, since: proposed, automaticEntry: automaticEntry) {
            if exactEntry, current.sameWrittenEditor(as:proposed), case .key(let key) = item.action,
               key.description == "return", reviewedEntry != nil { return }
            if let reviewedEntry, reviewedEntry.fields.confirmsReturn(
                item, after: reviewedEntry.input, from: proposed, in: current) { return }
            if current.browserTitleID != proposed.browserTitleID {
                throw refusal("page","当前标签页已变化，未向新页面发送按键或文字。")
            }
            if !current.canKeepCue(from: proposed) || current.focus.editorArea != proposed.focus.editorArea {
                throw refusal("recipient","窗口位置或输入目标已改变，未沿用旧操作。")
            }
            if case .key(let key) = item.action, key.key == "return" {
                throw refusal("submitTarget","没能核对当前输入内容或提交目标，未按回车。")
            }
            if item.closesBrowserTab(in:current.focus.bundle) {
                throw refusal(current.browserTitleID == nil ? "tabUnknown" : "tabReview",
                              "未能确认还是原来的标签页，这一步没有发出。")
            }
            throw refusal("scene","当前操作的目标已变化，未沿用旧操作。")
        }
    }
}

extension PlanItem {
    func closesBrowserTab(in bundle: String) -> Bool {
        guard BrowserNavigation.supports(bundle) else { return false }
        switch action {
        case .key(let chord), .hold(.combo(let chord), _), .sustain(.combo(let chord)):
            return chord.key == "w" && chord.modifiers.contains(.command)
        default: return false
        }
    }

    /// Native navigation tools and equivalent key events have the same recipient.
    package func isBrowserShortcut(in bundle: String) -> Bool {
        guard BrowserNavigation.supports(bundle), case .key(let chord) = action else { return false }
        let key = chord.description
        if let browserNavigation { return browserNavigation.shortcut == key }
        return key == "command+r" || BrowserNavigation.allCases.contains { $0.shortcut == key }
    }
}

extension Snapshot {
    // Some browsers supply neither a title nor a document for a new tab.
    // Do not treat two missing IDs or two flat, empty bands as a match.
    // Use only a fully visible, unchanged browser header with local detail.
    private func stableBrowserBar(since old:Snapshot, window:CGRect) -> Bool {
        guard window.width >= 320, window.height >= 180, window.minY > monitor.bounds.minY,
              otherWindow == old.otherWindow, let sample, let prior = old.sample,
              sample.width == prior.width, sample.height == prior.height else { return false }
        let header = CGRect(x:window.minX,y:window.minY,width:window.width,height:100)
        guard monitor.bounds.contains(header) else { return false }
        let corner = monitor.normalized(header.origin)
        let area = Patch(corner.x,corner.y,header.width / monitor.bounds.width,header.height / monitor.bounds.height)
        guard let a = sample.cropped(to:area), let b = prior.cropped(to:area),
              a.width >= 64, a.height >= 12, a.difference(from:b,threshold:8) == 0,
              let low = a.pixels.min(), let high = a.pixels.max(), Int(high) - Int(low) >= 40 else { return false }
        return true
    }

    /// Called both when advancing a sequence and immediately before dispatch.
    /// Keep the focus, tab and local target checks independent of motion
    /// elsewhere on the screen. Coordinates have their own checks above.
    func acceptsInput(_ item: PlanItem, since old: Snapshot, automaticEntry: Bool) -> Bool {
        let browser = item.isBrowserShortcut(in: focus.bundle)
        if browser {
            if item.closesBrowserTab(in: focus.bundle) {
                guard canKeepCue(from: old), browserTitleID == old.browserTitleID else { return false }
            } else if let previous = old.browserTitleID, let current = browserTitleID, previous != current {
                return false
            }
        }
        if browserTitleID != old.browserTitleID, (automaticEntry || (browserTitleID != nil && old.browserTitleID != nil)),
           (focus.textFocus == true || old.focus.textFocus == true) && !browser { return false }
        if automaticEntry, applicationRecipient(item,since:old) { return true }
        // Window commands address the browser, not a changing video, page
        // body or neighbouring app. Compare the actual recipient before
        // applying the global motion heuristic for unclassified actions.
        if browser, automaticEntry, case .key = item.action,
           canKeepCue(from:old), focus.editorArea == old.focus.editorArea,
           focus.process > 0, focus.window != 0, !focus.isDesktop,
           let bounds = windowBounds, !bounds.isEmpty, bounds.intersects(monitor.bounds),
           browserTitleID == old.browserTitleID {
            if browserTitleID != nil { return true }
            if item.closesBrowserTab(in:focus.bundle),
               verifiedTabSet != nil || stableBrowserBar(since:old, window:bounds) { return true }
        }
        if automaticEntry, stableEditor(for: item.action, since: old) { return true }
        if !significantlyDiffers(from: old) { return true }
        guard automaticEntry, !item.needsPermission, !Boundary.sensitive(item.reason),
              !Boundary.sensitive(item.target ?? ""), canKeepCue(from: old),
              focus.editorArea == old.focus.editorArea, !focus.isDesktop,
              focus.process > 0, focus.window != 0, !focus.bundle.isEmpty,
              let bounds = windowBounds, bounds.intersects(monitor.bounds),
              let sample, let previous = old.sample, sample.width == previous.width,
              sample.height == previous.height else { return false }
        // Count only motion in the actual keyboard recipient. For example
        // a playing video in an adjacent window cannot invalidate a key.
        if case .key = item.action, !browser, browserTitleID == old.browserTitleID,
           monitor.bounds.contains(bounds), !bounds.isEmpty, bounds != monitor.bounds {
            let origin = monitor.normalized(bounds.origin)
            let area = Patch(origin.x, origin.y, bounds.width / monitor.bounds.width,
                             bounds.height / monitor.bounds.height)
            if area.valid && sample.difference(from: previous, area: area) == 0 { return true }
        }
        switch item.action {
        case .otherWindow:
            guard let peer = item.destinationWindow, peer != 0, peer != focus.window else { return false }
            return peer == old.otherWindow && peer == otherWindow
        case .key(let chord):
            if browser {
                // Closing the active tab must not transfer to another page
                // just because both tabs belong to the same browser window.
                if chord.description == BrowserNavigation.close.shortcut {
                    return browserTitleID != nil && browserTitleID == old.browserTitleID
                }
                return true
            }
            switch chord.description {
            case "command+f", "command+n", "command+grave", "shift+command+grave": return true
            case "home", "end", "pageup", "pagedown": return focus.textFocus == false
            default: return false
            }
        case .scroll(_, nil):
            guard let mouse, mouse == old.mouse, mouse.valid,
                  bounds.contains(monitor.position(mouse)), browserTitleID == old.browserTitleID
            else { return false }
            return localChange(near: mouse, from: old) == false
        default: return false
        }
    }
}

extension NavigationPolicy {
    /// Drive mode decides whether to wait. Verification, focus, protected
    /// contexts and the user's request still decide whether an action is valid.
    func decision(_ item: PlanItem, goal: String, on scene: Snapshot, guide: Bool,
                  uncertainReading: Bool, resumingText: Bool, generated: Bool) -> ActionDecision {
        let result = boundary.decide(item, goal: goal, on: scene, mode: guide ? .coach : mode)
        guard runsDirectly, !guide else { return result }
        if case .block = result { return result }
        if uncertainReading || (resumingText && scene.shortRangeVerified) {
            return .block("目标文字存在识别差异，已停止。请说出明确的目标。")
        }
        // A suggested action cannot acquire new authority from the screen.
        // For example a web page saying "delete" does not allow the model to
        // delete a file when the task was to read its name.
        if generated {
            if item.closesBrowserTab(in: scene.focus.bundle) {
                // The planner has the whole conversation. Do not require an
                // exact verb/object match on one fragment for a single close.
                // A hold can repeat, and a modified close can affect many tabs.
                guard case .key(let chord) = item.action, chord.description == BrowserNavigation.close.shortcut else {
                    return .block("不能用长按或组合关闭多个标签页。")
                }
                guard !Self.declinedClose(goal) else { return .block("已按要求保留当前标签页。") }
                return .allow
            }
            var label = (item.target ?? "").normalized
            switch item.action {
            case .click(let point, _), .modifiedClick(let point, _):
                let captions = scene.words.filter { $0.area.contains(point) }
                label += captions.map(\.text).joined().normalized
            case .key(let chord):
                if ["delete","forwarddelete","command+delete"].contains(chord.description) { label += "删除" }
            default: break
            }
            for group in Self.consequences where label.hasAny(group) && !goal.normalized.hasAny(group) {
                return .block("这一步超出了原指令，未执行。" + item.action.label)
            }
        }
        if case .approve = result { return .allow }
        return result
    }

    private static func declinedClose(_ goal: String) -> Bool {
        let latest = RequestContinuity.latest(goal)
        return LocalIntent.isAsideOrRefusal(latest) ||
            latest.normalized.hasAny(["别关","不关","不要关","不要再关","取消关闭","算了","don'tclose","don’tclose","donotclose","neverclose"])
    }

    // The plural scope is explicit, not an unlimited count. Match an
    // entire independent instruction; qualifiers and exclusions stay out.
    static func requestsAllTabs(_ goal:String) -> Bool {
        let latest = RequestContinuity.latest(goal)
        let phrase = ConversationCue.revisedRequest(latest) ?? latest
        guard phrase.count <= 120, !declinedClose(phrase), !LiveRevision.literal(phrase),
              !phrase.hasAny(["?","？","吗","是否","如果","除了","保留","不要","能不能","比如","我说"]) else { return false }
        let text = SpokenContinuation.afterLead(phrase)
        let window = #"(?:当前窗口(?:中|里|内)?的?|这个窗口(?:中|里|内)?的?)?"#
        let target = #"(?:那个|这些|这边的?)?(?:所有|全部)的?(?:浏览器)?(?:标签页?|选项卡)"#
        let verb = #"(?:关掉|关闭|关上|关了|关)(?:一下)?"#
        let all = #"(?:都|全部|全)(?:都|全部)?"#
        let patterns = [verb + window + target,
                        "(?:把|将)?" + window + target + "(?:" + all + ")?" + verb,
                        "(?:把|将)?" + window + "(?:浏览器)?(?:标签页?|选项卡)" + all + verb]
        let ending = "(?:吧|了|啊|呀){0,2}"
        return patterns.contains { text.captures($0 + ending) != nil } ||
            text.captures(#"(?:please)?closeall(?:the)?(?:browser)?tabs(?:inthiswindow)?(?:please)?"#) != nil
    }

    /// Only consulted by InputRun after a close was already delivered.
    /// A changed tab is not a reason to replay the same shortcut.
    static func requestedTabClosures(_ goal: String) -> Int {
        guard !declinedClose(goal) else { return 0 }
        let opener = #"(?:ok|好[的吧]?|了吧|请你?|麻烦你?|帮我|给我|你|先|再|现在|可以|能不能|在浏览器[里中]?|please|(?:can|could|would)you|就|只|那|嗯|呃|哦|[,，。.…]){0,8}"#
        let verb = #"(?:关闭|关掉|关上|关了|关)(?:一下|下)?"#
        let end = "(?:吧|了|啊|呀|吗|一下){0,2}"
        let quantity = #"([两一二三四五六七八九十\d]{1,3})"#
        let counted = [
            opener + "(?:连续|依次)?" + verb + "(?:这)?" + quantity + "(?:个)?(?:标签页?|选项卡|页面|网页)" + end,
            opener + "close(?:these)?" + quantity + "(?:browser)?tabs(?:please)?"
        ]
        let positions = [
            opener + "(?:依次|分别)?" + verb + "(第.+?)" + end + "$",
            opener + "(?:把|将)?(第.+?)(?:都|全部|一起|一并)?" + verb + end + "$"
        ]
        // A short follow-up can refer to the earlier selection. A new
        // selection replaces it, including a correction down to one tab.
        let turns = goal.replacingOccurrences(of: "\n补充意见 ", with: LiveRevision.additionSeparator)
        for turn in turns.components(separatedBy: LiveRevision.additionSeparator).reversed() {
            if declinedClose(turn) { return 0 }
            for clause in QuoteScanner.clauses(turn).reversed() {
                guard !LiveRevision.literal(clause) else { continue }
                let words = clause.normalized.trimmingCharacters(in: CharacterSet(charactersIn: "，。！？,.!?…"))
                for pattern in counted {
                    if let match = words.captures(pattern), let count = Commands.count(match[1]) { return count }
                }
                guard words.contains("关") else { continue }
                for pattern in positions {
                    if let match = words.captures(pattern) { return distinctTabCount(match[1]) ?? 1 }
                }
                if words.hasAny(["标签","选项卡","页面","网页","只关","仅关"]) { return 1 }
            }
        }
        return 1
    }

    // Match the entire selection, not every number in the conversation.
    // The classifier and noun can be shared across list entries.
    private static func distinctTabCount(_ selection: String) -> Int? {
        let parts = selection.components(separatedBy: CharacterSet(charactersIn: "、,，和跟与及"))
        var indices = Set<Int>()
        var named = false
        for part in parts {
            guard let match = part.captures(#"第?([一二两三四五六七八九十0-9]{1,3})(?:个|张)?(标签页?|选项卡|页面|网页)?"#),
                  let index = Commands.count(match[1]), index > 0 else { return nil }
            indices.insert(index)
            if !match[2].isEmpty { named = true }
        }
        return named ? indices.count : nil
    }

    private static let consequences = [
        ["删除","移除","清空","抹掉","丢弃","废纸篓","delete","remove","erase","discard","trash"],
        ["发送","发给","发到","寄给","发一","发个","提交","发布","分享","共享","send","submit","publish","share","post"],
        ["支付","转账","付款","购买","买下","下单","订阅","pay","transfer","buy","purchase","subscribe","checkout"],
        ["授权","同意","允许","批准","authorize","allow","approve","agree"],
        ["安装","卸载","install","uninstall"]
    ]
}
