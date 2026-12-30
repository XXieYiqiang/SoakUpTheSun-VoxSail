import Foundation

/// The model can select the capability, never an application identifier or a
/// list of processes. Scope comes only from the admitted, standalone request.
package struct WorkspaceCommand: Equatable, Sendable {
    package enum Operation: Sendable { case quit, hide, minimize, closeWindow }
    package enum Scope: Equatable, Sendable {
        case named(String), front, frontBrowser, browsers
    }
    package let operation: Operation
    package let scope: Scope

    // A later qualifier can change the target set of a bulk operation.
    // Only reversible, foreground-only changes can lead the next clause.
    var reversibleInFront: Bool {
        (operation == .minimize || operation == .hide) && (scope == .front || scope == .frontBrowser)
    }

    func permitsDispatch(_ state: LiveCommand.State?) -> Bool {
        state == .ready || (reversibleInFront && (state == .listening || state == .separated))
    }

    package init?(_ words: String) {
        guard (2...100).contains(words.count), !words.contains(where: \.isNewline),
              !LiveRevision.literal(words), !words.hasAny(["取消","不要","别","暂时不","如果","还是","或者","比如","例如","假如","除了","保留","然后","再把","?","？"]) else { return nil }
        let text = words.normalized
        let lead = #"(?:[，,。!！]*(?:ok|好的?|现在|接下来|那就|那|麻烦你?|请你?|帮我|给我|你|赶紧|快点)){0,7}[，,。!！]*"#
        let end = #"(?:一下)?(?:吧|啊|呀|嘛|啦)?[。!！,，]*"#
        let verb = #"(退出|关闭|关掉|关了|关|隐藏|最小化)"#
        let noun = #"([\p{Han}a-z0-9.+_-]{1,58}?)"#
        var subject:String
        let action:String
        var collective = false
        if let m = text.captures(lead + verb + #"(?:一下)?"# + noun + end) {
            action = m[1]
            subject = m[2]
        } else if let m = text.captures(lead + #"(?:把|将)?"# + noun + #"((?:都|全部|全都)?)(?:给我|帮我)?"# + verb + end) {
            subject = m[1]
            collective = !m[2].isEmpty
            action = m[3]
        } else { return nil }
        guard !subject.isEmpty, !subject.hasAny(["标签","网页","页面","选项卡","文档","文件","除了","其他","其余","除外"]) else { return nil }
        if ["窗口","当前窗口","当前的窗口","这个窗口","本窗口","前台窗口"].contains(subject) {
            guard !collective, action != "退出", action != "隐藏" else { return nil }
            operation = action == "最小化" ? .minimize : .closeWindow
            scope = .front
            return
        }
        guard action != "最小化" else { return nil }
        operation = action == "隐藏" ? .hide : .quit
        if subject.captures(#"(?:所有|全部|全部的|所有的|每个|每一个)(?:已打开的|打开的|正在运行的)?浏览器(?:应用|程序)?"#) != nil
            || (subject == "浏览器" && collective) {
            scope = .browsers
        } else if ["浏览器","这个浏览器","当前浏览器","当前的浏览器"].contains(subject), !collective {
            scope = .frontBrowser
        } else if ["当前应用","当前的应用","这个应用","前台应用","当前程序","这个软件","当前软件"].contains(subject), !collective {
            scope = .front
        } else {
            guard !collective, !["啊","呀","吧","啦","嘛","一下","这个","那个","它","他","她"].contains(subject),
                  !subject.hasAny(["所有","全部","窗口","每个","以及","并且"]),
                  Boundary.permitsAppName(subject) else { return nil }
            if let browser = BrowserSearch.Browser.exactName(subject), browser != .system { subject = browser.name.normalized }
            scope = .named(subject)
        }
    }
}

package struct WorkspaceResult: Sendable {
    package let count: Int
    package let completed: Int
    package let sent: Int
    package let detail: String
    package init(count: Int, completed: Int, sent: Int, detail: String) {
        self.count = count
        self.completed = completed
        self.sent = sent
        self.detail = detail
    }
}

@MainActor package protocol WorkspaceManaging: WorkSurface {
    func supportsWorkspace(_ command: WorkspaceCommand) -> Bool
    func manage(_ command: WorkspaceCommand, in scene: Snapshot,
                current: @MainActor () -> Bool) async throws -> WorkspaceResult
}
