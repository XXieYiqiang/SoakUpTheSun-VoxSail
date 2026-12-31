import AppKit
import ApplicationServices
import SailCore

/// Capabilities bind to running instances, not names at retry time. No force
/// quit, shell, synthetic close shortcuts or dismissal of save prompts.
@MainActor enum WorkspaceExecution {
    @MainActor private struct Instance {
        let app: NSRunningApplication
        let id: String
        let launch: Date

        init?(_ app: NSRunningApplication) {
            guard app.activationPolicy == .regular, !app.isTerminated, app.processIdentifier > 0,
                  app.processIdentifier != SystemView.thisPID, let id = app.bundleIdentifier,
                  !id.isEmpty, let launch = app.launchDate, !Boundary.restricted(id),
                  id != Bundle.main.bundleIdentifier, id != "com.apple.finder" else { return nil }
            self.app = app
            self.id = id
            self.launch = launch
        }
        var browser: Bool {
            BrowserNavigation.supports(id) || ["com.brave.browser","com.vivaldi.vivaldi",
                "company.thebrowser.browser","com.operasoftware.opera","com.apple.safaritechnologypreview",
                "org.mozilla.firefoxdeveloperedition","org.chromium.chromium","com.google.chrome.canary",
                "com.microsoft.edgemac.beta","com.microsoft.edgemac.dev","com.microsoft.edgemac.canary",
                "app.zen-browser.zen"].contains(id.lowercased())
        }
        func matches(_ name: String) -> Bool {
            if let known = Applications.aliases[name] { return id.lowercased() == known.lowercased() }
            return app.localizedName?.normalized == name || app.bundleURL?.deletingPathExtension().lastPathComponent.normalized == name
        }
        var valid: Bool {
            guard let live = NSRunningApplication(processIdentifier:app.processIdentifier) else { return false }
            return !app.isTerminated && live.launchDate == launch && live.bundleIdentifier == id
        }
    }

    static func supports(_ command: WorkspaceCommand) -> Bool {
        if case .named(let name) = command.scope {
            return Applications.liveNames.contains(name) ||
                NSWorkspace.shared.runningApplications.contains { Instance($0)?.matches(name) == true }
        }
        return true
    }

    private static func targets(_ command: WorkspaceCommand, scene: Snapshot) throws -> [Instance] {
        let apps = NSWorkspace.shared.runningApplications.compactMap(Instance.init)
        switch command.scope {
        case .browsers: return apps.filter(\.browser)
        case .named(let name):
            let selected = apps.filter { $0.matches(name) }
            guard selected.count <= 1 else { throw SailError("有多个同名应用实例，未批量操作。") }
            return selected
        case .front, .frontBrowser:
            guard !scene.focus.isDesktop, let front = apps.first(where: {
                $0.app.processIdentifier == scene.focus.process && $0.id == scene.focus.bundle &&
                $0.launch == scene.focus.launched && $0.app.isActive
            }), command.scope != .frontBrowser || front.browser else {
                throw SailError("无法核对指令对应的前台应用，未执行。")
            }
            return [front]
        }
    }

    private static func windowButton(_ operation: WorkspaceCommand.Operation, in scene: Snapshot) throws -> AXUIElement {
        let focus = scene.focus
        let app = AXUIElementCreateApplication(focus.process)
        AXUIElementSetMessagingTimeout(app,0.06)
        let key = operation == .minimize ? kAXMinimizeButtonAttribute : kAXCloseButtonAttribute
        guard focus.window != 0, let bounds = scene.windowBounds,
              SystemView.frontWindow(process:focus.process,windows:SystemView.windows())?.id == focus.window,
              let window = NativeElement.child(app,kAXFocusedWindowAttribute,owner:focus.process),
              case .bounds(let frame) = AccessibilityProbe.frame(of:window),
              AccessibilityProbe.sameFrame(frame,bounds),
              AccessibilityProbe.attribute(window,kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
              let button = NativeElement.child(window,key,owner:focus.process),
              AccessibilityProbe.attribute(button,kAXEnabledAttribute) as? Bool == true else {
            throw SailError("当前窗口没有可核对的系统窗口按钮。")
        }
        return button
    }

    static func perform(_ command: WorkspaceCommand, in scene: Snapshot,
                        ready: @MainActor () -> Bool) async throws -> WorkspaceResult {
        let group = try targets(command,scene:scene)
        let window = command.operation == .closeWindow || command.operation == .minimize
        let verb: String
        switch command.operation {
        case .closeWindow: verb = "关闭窗口"
        case .minimize: verb = "最小化窗口"
        case .quit: verb = "退出应用"
        case .hide: verb = "隐藏应用"
        }
        var sent = 0, completed = 0
        func result(_ note:String) -> WorkspaceResult {
            WorkspaceResult(count:group.count,completed:completed,sent:sent,detail:note)
        }
        guard !group.isEmpty else { return result("没有找到正在运行的匹配应用，未发送操作。") }
        for instance in group {
            try Task.checkCancellation()
            guard ready(), instance.valid else { return result("应用实例或任务已变化，停止后续操作。") }
            let app = instance.app
            if command.operation == .hide && app.isHidden { completed += 1; continue }
            let button = window ? try windowButton(command.operation,in:scene) : nil
            guard ready(), instance.valid, button == nil || app.isActive else { return result("目标已变化，未继续。") }
            let began = ProcessInfo.processInfo.systemUptime
            try InputMoment.current?.checkAdmission()
            InputMoment.current?.note(.control, at:began)
            let accepted: Bool
            if let button {
                accepted = AXUIElementPerformAction(button,kAXPressAction as CFString) == .success
            } else {
                accepted = command.operation == .quit ? app.terminate() : app.hide()
            }
            guard accepted else { return result("系统未确认\(verb)请求，未重试。") }
            sent += 1
            let deadline = ContinuousClock.now.advanced(by:.seconds(1.6))
            func confirmed() -> Bool {
                if window {
                    // Disappearance from a nonempty on-screen list proves the
                    // original window left the screen, not that a file was saved.
                    let list = SystemView.windows()
                    return !list.isEmpty && !list.contains { $0.id == scene.focus.window && $0.process == scene.focus.process }
                }
                return command.operation == .hide ? app.isHidden : app.isTerminated
            }
            while !confirmed() {
                guard ContinuousClock.now < deadline else {
                    return result("已发送\(verb)请求，已核实 \(completed)/\(group.count)。请留意保存提示，未重复发送。")
                }
                try await Task.sleep(for:.milliseconds(55))
            }
            completed += 1
        }
        return result("\(verb)已核实 \(completed)/\(group.count)。")
    }
}

enum NativeElement {
    static func owned(_ raw: CFTypeRef?, by pid: pid_t) -> AXUIElement? {
        guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let element = raw as! AXUIElement
        var owner:pid_t = 0
        guard AXUIElementGetPid(element,&owner) == .success, owner == pid else { return nil }
        AXUIElementSetMessagingTimeout(element,0.05)
        return element
    }
    static func child(_ item: AXUIElement, _ key:String, owner:pid_t) -> AXUIElement? {
        owned(AccessibilityProbe.attribute(item,key),by:owner)
    }
}
