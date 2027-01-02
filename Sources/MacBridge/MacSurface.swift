import AppKit
import ApplicationServices
import Carbon.HIToolbox
import SailCore

@MainActor public enum Applications {
    static let aliases: [String: String] = [
        "备忘录": "com.apple.Notes", "笔记": "com.apple.Notes", "notes": "com.apple.Notes",
        "计算器": "com.apple.calculator", "calculator": "com.apple.calculator", "日历": "com.apple.iCal",
        "calendar": "com.apple.iCal",
        "文本编辑": "com.apple.TextEdit", "文本编辑器": "com.apple.TextEdit", "记事本": "com.apple.TextEdit",
        "textedit": "com.apple.TextEdit",
        "访达": "com.apple.finder", "finder": "com.apple.finder", "邮件": "com.apple.mail", "mail": "com.apple.mail",
        "提醒事项": "com.apple.reminders", "reminders": "com.apple.reminders", "音乐": "com.apple.Music",
        "地图": "com.apple.Maps",
        "信息": "com.apple.MobileSMS", "照片": "com.apple.Photos", "预览": "com.apple.Preview", "翻译": "com.apple.Translate",
        "safari": "com.apple.Safari", "safari浏览器": "com.apple.Safari", "苹果浏览器": "com.apple.Safari",
        "系统设置": "com.apple.systempreferences", "设置": "com.apple.systempreferences", "appstore": "com.apple.AppStore",
        "时钟": "com.apple.clock", "天气": "com.apple.weather", "无边记": "com.apple.freeform", "图书": "com.apple.iBooksX",
        "chrome": "com.google.Chrome", "谷歌浏览器": "com.google.Chrome", "googlechrome": "com.google.Chrome",
        "edge": "com.microsoft.edgemac", "火狐": "org.mozilla.firefox", "firefox": "org.mozilla.firefox",
        "微信": "com.tencent.xinWeChat", "wechat": "com.tencent.xinWeChat", "钉钉": "com.alibaba.DingTalkMac",
        "飞书": "com.electron.lark", "钉钉会议": "com.alibaba.DingTalkMac", "qq": "com.tencent.qq",
        "word": "com.microsoft.Word", "excel": "com.microsoft.Excel", "ppt": "com.microsoft.Powerpoint",
        "keynote": "com.apple.iWork.Keynote", "pages": "com.apple.iWork.Pages", "numbers": "com.apple.iWork.Numbers",
        // The current bundle can be displayed as ChatGPT. Resolve the
        // product name by identity, never by suffix matching another app.
        "codex": "com.openai.codex",
    ]
    private static let defaults: Set<String> = Set(aliases.compactMap { key, bundle in
        Boundary.restricted(bundle) ? nil : key
    }).union(["浏览器", "browser"])
    public private(set) static var liveNames = defaults
    private static var refreshing = false

    /// Discover names while the service is connecting. The actual path is
    /// always resolved again at dispatch, including the existing checks on
    /// bundle identity, restricted applications and duplicate names.
    static func prepareLiveNames() {
        guard !refreshing else { return }
        refreshing = true
        let own = Bundle.main.bundleIdentifier
        let scan = Task.detached(priority:.utility) { InstalledApplications.scan(excluding:own) }
        Task { @MainActor in
            let names = await scan.value
            liveNames = defaults.union(names.subtracting(aliases.keys))
            refreshing = false
        }
    }

    public static func resolve(_ input: String) throws -> URL {
        guard Boundary.permitsAppName(input) else { throw SailError("请提供已安装的应用名称。") }
        let normalized = input.normalized
        let workspace = NSWorkspace.shared
        var result: URL?
        if normalized == "浏览器" || normalized == "browser" {
            if let scheme = URL(string: "https://example.org/") { result = workspace.urlForApplication(toOpen: scheme) }
        } else if let identifier = aliases[normalized] {
            result = workspace.urlForApplication(withBundleIdentifier: identifier)
        }
        if result == nil {
            let candidates: Set<URL> = Set(
                InstalledApplications.locations.flatMap { dir -> [URL] in
                    return
                        ((try? FileManager.default.contentsOfDirectory(
                            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
                        .filter { url in
                            guard url.pathExtension == "app" else { return false }
                            let name = url.deletingPathExtension().lastPathComponent.normalized
                            if name == normalized { return true }
                            let localized = FileManager.default.displayName(atPath: url.path).normalized
                            return localized == normalized || localized == normalized + ".app"
                        }
                })
            guard candidates.count == 1 else {
                if candidates.isEmpty { throw ApplicationNotFound(input) }
                throw SailError("有多个同名应用，请先手动切换到目标应用。")
            }
            result = candidates.first
        }
        guard let url = result?.resolvingSymlinksInPath(), url.isFileURL, url.pathExtension == "app",
            let bundle = Bundle(url: url), let id = bundle.bundleIdentifier, id != Bundle.main.bundleIdentifier,
            bundle.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == "APPL"
        else {
            throw SailError("不能将该目标作为应用程序打开。")
        }
        guard !Boundary.restricted(id) || id == "com.apple.systempreferences" else {
            throw SailError("请亲自打开和操作受保护的应用。")
        }
        return url
    }

    static func open(_ name: String) async throws -> NSRunningApplication {
        let url = try resolve(name)
        try Task.checkCancellation()
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.addsToRecentItems = false
        try InputMoment.current?.checkAdmission()
        InputMoment.current?.note(.control)
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        try Task.checkCancellation()
        try await waitForFront(app)
        return app
    }

    static func browse(_ url: URL, with preferred: BrowserSearch.Browser) async throws -> NSRunningApplication {
        let browser = try resolve(preferred.name)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.addsToRecentItems = false
        try Task.checkCancellation()
        try InputMoment.current?.checkAdmission()
        InputMoment.current?.note(.control)
        let app = try await NSWorkspace.shared.open([url], withApplicationAt: browser, configuration: config)
        // Once handed to the browser, never retry this request on a focus timeout.
        try Task.checkCancellation()
        try await waitForFront(app)
        return app
    }

    static func waitForFront(_ app: NSRunningApplication) async throws {
        for _ in 0..<65 {
            try Task.checkCancellation()
            if app.isTerminated { break }
            if app.processIdentifier == SystemView.foreground?.processIdentifier && app.isFinishedLaunching {
                try await Task.sleep(for: .milliseconds(150))
                if app.processIdentifier == SystemView.foreground?.processIdentifier { return }
            }
            try await Task.sleep(for: .milliseconds(95))
        }
        throw SailError("目标应用没有进入前台，已取消后续动作。")
    }
}

@MainActor public final class MacSurface: SliderRangeSurface, WorkspaceManaging, BrowserChecking, SettlingSurface, PointerPresenting, AdaptiveCaptureSurface, PlanningSurface {
    package weak var mediaSource: ScreenCall?
    package var usesSystemCursor: Bool { automaticOperation() && sharedDisplay != nil }
    package var suppressPointerMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    package func pointerAnchor(on screen: Monitor) -> Spot? {
        guard let location = CGEvent(source: nil)?.location, screen.bounds.contains(location) else { return nil }
        return screen.normalized(location)
    }

    public var desktopLaunchNames: Set<String>? {
        guard sharedDisplay != nil else { return nil }
        if let app = SystemView.external {
            // Closing the last browser window can leave the browser active.
            // A windowless application can be relaunched, never clicked.
            guard let bundle = app.bundleIdentifier, !Boundary.restricted(bundle),
                  app.activationPolicy == .regular,
                  SystemView.frontWindow(process:app.processIdentifier,windows:SystemView.windows()) == nil,
                  !SystemView.current().0.secure
            else { return nil }
        }
        return Applications.liveNames
    }

    public func browserIsFrontmost(_ browser: BrowserSearch.Browser) -> Bool {
        guard let expected = try? Applications.resolve(browser.name),
              let foreground = SystemView.foreground?.bundleURL else { return false }
        return foreground.resolvingSymlinksInPath() == expected.resolvingSymlinksInPath()
    }

    public let rehearsal = false
    private let reader = ScreenReader()
    var editorOverlay:EditorOverlay? { reader.editorOverlay }
    private var lastOpening:(name:String,owner:NSRunningApplication)?
    package func activeBurstRate(for display: UInt32) -> Int? {
        reader.activeBurstRate(for: display)
    }
    private let driver = InputDriver.mac()
    package var cursorFeedback: ((CursorFeedback) -> Void)? {
        get { driver.cursorFeedback }
        set { driver.cursorFeedback = newValue }
    }
    /// The user may enable this locally until quit. Never persisted.
    public var checksShortRanges = false
    public var speed: Pace = .regular
    public var cadence = Cadence() {
        didSet {
            let profile = cadence.normalized
            captureFPS = profile.fps
            reader.adaptiveFrameRate = profile.adaptiveCapture
        }
    }
    private var beforeValidation: CGPoint?
    private var idleSample: PointerQuietTime.Witness?
    public var captureFPS = Cadence().fps {
        didSet {
            reader.adaptiveFrameRate = false
            reader.frameRate = captureFPS == 0 ? 0 : min(60, max(5, captureFPS))
        }
    }
    public var previous: NSRunningApplication?
    private var sharedDisplay: Monitor?
    private var focusRequest: (pid: pid_t, until: ContinuousClock.Instant)?
    public var reserved = Set<Chord>()
    public var covered: (CGPoint) -> Bool = { _ in false }
    public var automaticOperation: () -> Bool = { false }
    public var readyForInput: () -> Bool = { false }
    public var beforePrepare: () -> Void = {}

    public init() {
        previous = SystemView.external
        reader.frameRate = captureFPS
        reader.adaptiveFrameRate = cadence.adaptiveCapture
        reader.liveSource = { [weak self] display in
            guard let self, sharedDisplay == display, focusRequest == nil, automaticOperation(),
                  !driver.sustained, hardwareIsIdle else { return nil }
            return mediaSource?.liveReader(on:display)
        }
    }

    /// Ordering the dashboard out does not necessarily transfer activation.
    /// Restore only a visible, ordinary window on the chosen display, and
    /// only while VoxSail still owns the foreground. Don't launch any app.
    public func beginSharing(_ screen: Monitor, returningFocus: Bool) {
        reader.editorOverlay = nil
        idleSample = nil
        reader.invalidatePlanningFrames()
        sharedDisplay = screen
        focusRequest = nil
        if returningFocus { yieldDashboard(on: screen) }
    }

    public func endSharing() {
        idleSample = nil
        lastOpening = nil
        reader.clear()
        sharedDisplay = nil
        focusRequest = nil
    }

    private func yieldDashboard(on screen: Monitor) {
        guard NSApp.isActive, SystemView.foreground?.processIdentifier == SystemView.thisPID,
              let pid = SystemView.returnCandidate(previous: previous?.processIdentifier,
                                                  windows: SystemView.windows(), screen: screen),
              let app = NSRunningApplication(processIdentifier: pid),
              app.activationPolicy == .regular, app.isFinishedLaunching, !app.isTerminated, !app.isHidden,
              let bundle = app.bundleIdentifier, bundle != Bundle.main.bundleIdentifier,
              !Boundary.restricted(bundle),
              !SystemView.current().0.secure,
              AccessibilityProbe.focused(process: pid)?.secure != true,
              SystemView.foreground?.processIdentifier == SystemView.thisPID else { return }
        NSApp.yieldActivation(to: app)
        if app.activate(options: []) {
            focusRequest = (pid, .now.advanced(by: .milliseconds(800)))
        }
    }

    public func prepare() async throws {
        idleSample = nil
        try Task.checkCancellation()
        if let screen = sharedDisplay {
            beforePrepare()
            if let request = focusRequest, request.until <= .now || SystemView.external != nil { focusRequest = nil }
            if focusRequest == nil { yieldDashboard(on: screen) }
            return
        }
        let active = SystemView.external ?? previous
        beforePrepare()
        if let app = active, !app.isTerminated, app.processIdentifier != SystemView.thisPID,
            app.processIdentifier != SystemView.foreground?.processIdentifier
        {
            NSApp.yieldActivation(to: app)
            _ = app.activate(options: [])
            try await Applications.waitForFront(app)
        }
    }

    public func newSpeechTurn(onset:TimeInterval? = nil) {
        reader.heard(at:onset)
    }

    public func observe(_ need: CaptureNeed, displayID: UInt32?) async throws -> Snapshot {
        try await observe(need, displayID: displayID, requireFresh: false)
    }

    package func observeFreshImage(displayID: UInt32?) async throws -> Snapshot {
        try await observe(.image, displayID: displayID, requireFresh: true)
    }

    package func observePlanningImage(displayID:UInt32) async throws -> Snapshot {
        guard let sharedDisplay, sharedDisplay.id == displayID, focusRequest == nil,
              automaticOperation(), !reader.strict, !driver.sustained, hardwareIsIdle,
              reader.frameRate > 0, let mediaSource else {
            return try await observe(.image,displayID:displayID)
        }
        let result = try await reader.read(.image,displayID:displayID,adaptive:true,allowDesktop:true,
                                     planning:{ [weak self,weak mediaSource] in
            guard let self, self.sharedDisplay == sharedDisplay, self.focusRequest == nil,
                  self.automaticOperation(), !self.driver.sustained, self.hardwareIsIdle else { return nil }
            return mediaSource?.planningSample(on:sharedDisplay)
        })
        noteIdlePosition(result)
        return result
    }

    private func observe(_ need: CaptureNeed, displayID: UInt32?, requireFresh: Bool) async throws -> Snapshot {
        try Task.checkCancellation()
        // Only wait for our own pending activation. A native launch/search
        // needs no other app, and an input recheck must never change target.
        if need != .metadata, !reader.strict, let request = focusRequest {
            focusRequest = nil
            while ContinuousClock.now < request.until {
                let front = SystemView.foreground?.processIdentifier
                if let front, front != SystemView.thisPID {
                    guard front == request.pid else {
                        throw SailError("前台窗口已更换，请在目标窗口重新发出指令。")
                    }
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        let desktop = sharedDisplay.map { $0.id == displayID && CGDisplayBounds($0.id) == $0.bounds } == true
        let image = try await reader.read(need, displayID: displayID, adaptive: automaticOperation(),
                                          allowDesktop: desktop, requireFresh: requireFresh)
        if need != .metadata { noteIdlePosition(image) }
        return image
    }

    private func noteIdlePosition(_ scene: Snapshot) {
        idleSample = nil
        guard sharedDisplay == scene.monitor, beforeValidation == nil, !driver.sustained,
              focusRequest == nil, cadence.pipeline, speed != .gentle,
              automaticOperation(), !scene.focus.secure, hardwareIsIdle else { return }
        let location = SystemView.mouse
        guard scene.monitor.bounds.contains(location) else { return }
        idleSample = .init(point:location,at:ProcessInfo.processInfo.systemUptime)
    }

    public func refine(_ term: String, in scene: Snapshot) async throws -> [WordBox] {
        try await TextVision.refine(term, scene: scene)
    }
    private var hardwareIsIdle: Bool {
        var flags = CGEventSource.flagsState(.hidSystemState)
        var buttons = NSEvent.pressedMouseButtons
        // Ignore only the exact input under our current lease. The event
        // monitor still revokes it on any untagged physical event.
        switch driver.retained {
        case .modifier(let mod): flags.remove(KeyboardLayout.physical(mod).1)
        case .button(let side,_): buttons &= ~(side == .secondary ? 2 : 1)
        default: break
        }
        return flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift]).isEmpty && buttons == 0
    }
    public func awaitNeutralInput() async throws {
        try Task.checkCancellation()
        // Global hotkeys fire on key-down. Do not pass those modifiers through to the
        // target. A fresh screenshot still follows this wait, before any actual input.
        beforeValidation = nil
        var still = PointerQuietTime(cadence)
        let earlier = idleSample
        idleSample = nil
        if let earlier, let display = sharedDisplay, focusRequest == nil, !driver.sustained,
           cadence.pipeline, speed != .gentle, automaticOperation(), readyForInput(),
           !IsSecureEventInputEnabled(), let anyInput = CGEventType(rawValue: UInt32.max) {
            // kCGAnyInputEventType is a macro not imported into Swift.
            // Only the elapsed time is read, never the keys or event payload.
            let position = SystemView.mouse
            let age = CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:anyInput)
            let hardware = CGEventSource.secondsSinceLastEventType(.hidSystemState,eventType:anyInput)
            if display.bounds.contains(position),
               still.covered(by:earlier,point:position,time:ProcessInfo.processInfo.systemUptime,
                             hardwareIdle:hardwareIsIdle,eventAge:age,hardwareEventAge:hardware) {
                reader.strict = true
                beforeValidation = position
                return
            }
        }
        while true {
            try Task.checkCancellation()
            let position = SystemView.mouse
            switch still.check(
                point: position, hardwareIdle: hardwareIsIdle, time: ProcessInfo.processInfo.systemUptime)
            {
            case .allow:
                reader.strict = true
                beforeValidation = position
                return
            case .giveUp: throw SailError("检测到你仍在操作键鼠，已放弃本次输入。")
            case .wait: try await Task.sleep(for: still.nextCheck)
            }
        }
    }
    public var inputIsHeld: Bool { driver.sustained }
    public func releaseInputs() { releaseDriver(keepingWrite:nil) }

    package func releaseInputs(keepingWrite version:UUID) {
        // At handoff the previous worker can already be inactive. Only the
        // same operating call can retain evidence. Sending a key still
        // requires a live worker and a new target check.
        guard let call = mediaSource, call.state == .sharing, call.operating,
              let screen = sharedDisplay, screen == call.monitor, screen == reader.editorOverlay?.monitor,
              hardwareIsIdle, !IsSecureEventInputEnabled() else {
            releaseDriver(keepingWrite:nil)
            return
        }
        releaseDriver(keepingWrite:version)
    }

    private func releaseDriver(keepingWrite version:UUID?) {
        idleSample = nil
        lastOpening = nil
        let wasHeld = driver.sustained
        driver.releaseAll()
        beforeValidation = nil
        // Cancel outstanding reads and discard all local caches even if no
        // key was pressed. Only a release changes the separate media feed.
        reader.clear(physicalChange:wasHeld,keepingWrite:version)
    }

    package func supportsWorkspace(_ command: WorkspaceCommand) -> Bool {
        WorkspaceExecution.supports(command)
    }

    package func manage(_ command: WorkspaceCommand, in scene: Snapshot,
                        current: @MainActor () -> Bool) async throws -> WorkspaceResult {
        guard let origin = beforeValidation, supportsWorkspace(command) else {
            throw SailError("无法确认应用操作的范围。")
        }
        beforeValidation = nil
        idleSample = nil
        lastOpening = nil
        defer { reader.invalidatePlanningFrames() }
        return try await WorkspaceExecution.perform(command, in:scene) {
            let mouse = SystemView.mouse
            return current() && !Task.isCancelled && !scene.focus.secure && SystemView.canControl() &&
                !IsSecureEventInputEnabled() && readyForInput() && hardwareIsIdle && !inputIsHeld &&
                automaticOperation() && (sharedDisplay == nil || sharedDisplay == scene.monitor) &&
                hypot(mouse.x - origin.x,mouse.y - origin.y) < 2
        }
    }

    package func adjustRange(_ request: SliderRangeRequest, hint: SailAction, in scene: Snapshot,
                             current: @escaping @MainActor () -> Bool) async throws -> SliderRangeResult {
        guard let origin = beforeValidation, !driver.sustained, driver.pressedCount == 0,
              hardwareIsIdle, !scene.focus.secure, scene.focus.process != SystemView.thisPID,
              scene.sameRangeWindow(as:scene), let spot = hint.point else {
            throw SailError("缺少滑杆输入前的窗口或键鼠检查。")
        }
        beforeValidation = nil
        idleSample = nil
        lastOpening = nil
        defer { reader.invalidatePlanningFrames() }
        let hover: Bool
        if case .hover = hint { hover = true } else { hover = false }
        let operation = SliderRangeDrive(request:request, scene:scene, hint:scene.monitor.position(spot), hover:hover,
            origin:origin, driver:driver, speed:speed,
            ready:{ [self] point in
                current() && readyForInput() && automaticOperation() && !IsSecureEventInputEnabled()
                    && SystemView.canControl() && !covered(point) && !driver.sustained
                    && (hardwareIsIdle || driver.pressedCount > 0) && (sharedDisplay == nil || sharedDisplay == scene.monitor)
            }, capture:{ [self] in
                try await observe(.words,displayID:scene.monitor.id,requireFresh:true)
            })
        return try await operation.run()
    }

    public func perform(_ item: PlanItem, verified: Snapshot, progress: @escaping @MainActor (Int) -> Void) async throws
    {
        let previousEditor = reader.editorOverlay
        let moment = InputMoment.current
        // A final preflight can fail before key-down. The receipt can
        // still be rechecked on an explicit follow-up. Never restore a
        // witness invalidated by a concurrent takeover, stop or new write.
        let protectedWrite:UUID?
        if case .key(let key) = item.action, key.description == "return" {
            protectedWrite = moment?.entryVersion
        } else { protectedWrite = nil }
        if protectedWrite != previousEditor?.version { reader.editorOverlay = nil }
        defer {
            if let protectedWrite, moment?.first != nil, reader.editorOverlay?.version == protectedWrite {
                reader.editorOverlay = nil
            }
        }
        idleSample = nil
        defer { reader.invalidatePlanningFrames() }
        lastOpening = nil
        try InputMoment.current?.checkAdmission()
        try Boundary(reserved: reserved).validate(item.action)
        if case .visit(let site) = item.action {
            guard let page = BrowserDestination(page:site.url) else { throw SailError("无法核对指定的网址。") }
            _ = try await browse(page,with:.system,in:verified)
            return
        }
        if case .webSearch(let query) = item.action {
            let destination = try BrowserDestination(search:query,locale:.current)
            let browser = try await browse(destination,with:query.browser,in:verified)
            if let bundle = browser.bundleIdentifier,
               BrowserNavigation.supports(bundle), let moment = InputMoment.current {
                let pid = browser.processIdentifier
                moment.searchLanding = { [weak self] in
                    guard let self, !browser.isTerminated, SystemView.external == browser, self.hardwareIsIdle,
                          !IsSecureEventInputEnabled(), let front = SystemView.frontWindow(process:pid,windows:SystemView.windows()),
                          self.sharedDisplay?.bounds.intersects(front.bounds) != false else { return .pending }
                    let box = front.bounds
                    let job = Task.detached(priority:.userInitiated) {
                        BrowserTabs.landing(destination,process:pid,bounds:box,bundle:bundle)
                    }
                    let result = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
                    guard !Task.isCancelled, self.hardwareIsIdle, !browser.isTerminated, SystemView.external == browser,
                          !IsSecureEventInputEnabled(), SystemView.frontWindow(process:pid,windows:SystemView.windows())?.id == front.id
                    else { return .pending }
                    return result
                }
            }
            return
        }
        if case .launch(let app) = item.action {
            let owner = try await Applications.open(app)
            try Task.checkCancellation()
            if automaticOperation(), sharedDisplay != nil { lastOpening = (app,owner) }
            return
        }
        guard SystemView.canControl() else { throw SailError("请先在「权限」中允许辅助功能，才能代你操作。") }
        guard readyForInput() else { throw SailError("无法监听人工接管。请检查输入监控权限后重试。") }
        try Task.checkCancellation()
        let expected = verified.focus
        let monitor = verified.monitor
        let desktop = expected.isDesktop && sharedDisplay == monitor
        guard expected.process > 0, expected.process != SystemView.thisPID || desktop else { throw SailError("声帆不会向自己的窗口输入。") }
        guard !verified.focus.secure, !Boundary.restricted(expected.bundle) else { throw SailError("请亲自操作当前窗口。") }
        var effective = item.action
        if let roster = verified.verifiedTabSet {
            guard case .key(let chord) = effective, chord.description == BrowserNavigation.close.shortcut,
                  await tabs(in:verified) == roster else {
                throw SailError("当前窗口的标签页已增减或选中项已变，未继续关闭。")
            }
            try Task.checkCancellation()
        }
        if let operation = item.browserNavigation {
            guard BrowserNavigation.supports(expected.bundle), !expected.isDesktop, expected.window != 0,
                  !driver.sustained, automaticOperation(), sharedDisplay == nil || sharedDisplay == monitor,
                  case .key(let key) = effective, key.description == operation.shortcut
            else { throw SailError("浏览器已切换，未发送窗口或标签页快捷键。") }
        }
        if case .scroll(let amount, nil) = effective {
            guard let anchor = verified.scrollAnchor else { throw SailError("未找到可滚动的窗口区域。") }
            effective = .scroll(amount, anchor)
        }
        // A desktop frame has no keyboard recipient. Resolve visible pointer
        // targets on the shared monitor; observe again after activation.
        if desktop {
            switch effective {
            case .click, .hover, .scroll: break
            default: throw SailError("桌面没有输入焦点。请先选中目标或打开应用。")
            }
        }
        var desktopTarget: SystemView.VisibleWindow?
        let recipient: UInt32?
        if let p = effective.point {
            let position = monitor.position(p)
            guard !covered(position) else {
                switch effective {
                case .scroll, .click, .hover: throw ObstructedTarget(reason:.covered)
                default: throw SailError("提示栏遮住了目标，请移动提示栏后再试。")
                }
            }
            let automaticPointer: Bool
            switch effective {
            case .click: automaticPointer = automaticOperation()
            case .hover: automaticPointer = automaticOperation() && !driver.sustained && driver.pressedCount == 0
            default: automaticPointer = false
            }
            func pressMenu() throws -> Bool {
                guard case .click(_, .single) = effective, !desktop, !item.needsPermission,
                      !item.reuseLinkTab, !driver.sustained, driver.pressedCount == 0,
                      item.destinationWindow == nil, item.browserNavigation == nil,
                      !item.requiresNativePress || item.target != nil,
                      automaticOperation(), expected.window != 0, let origin = beforeValidation else { return false }
                let pressed = try NativeMenu.press(position,focus:expected,label:item.target) {
                    let mouse = SystemView.mouse
                    let front = SystemView.current().0
                    return front.sameWindow(as:expected) && !front.secure && !IsSecureEventInputEnabled() &&
                        readyForInput() && hardwareIsIdle && automaticOperation() && !covered(position) &&
                        (sharedDisplay == nil || sharedDisplay == monitor) && CGDisplayBounds(monitor.id) == monitor.bounds &&
                        hypot(mouse.x-origin.x,mouse.y-origin.y) < 2
                }
                if pressed {
                    beforeValidation = nil
                    cursorFeedback?(.activated(position))
                }
                return pressed
            }
            if item.requiresMenuPress {
                guard try pressMenu() else { throw ObstructedTarget(reason:.unresolved) }
                return
            }
            if desktop {
                desktopTarget = try SystemView.desktopTarget(at: position, on: monitor)
                recipient = nil
            } else {
                do {
                    recipient = try SystemView.checkOwner(at: position, expected: expected, automaticPointer: automaticPointer)
                } catch let blocked as ObstructedTarget {
                    if try pressMenu() { return }
                    // The Dock and Finder desktop can remain visible beside a
                    // regular app. An unrelated overlapping app is not the Dock.
                    guard automaticPointer, case .click = effective, sharedDisplay == monitor,
                          let target = try? SystemView.desktopTarget(at: position, on: monitor),
                          let id = NSRunningApplication(processIdentifier: target.process)?.bundleIdentifier?.lowercased(),
                          id == "com.apple.dock" || (id == "com.apple.finder" && target.layer < 0)
                    else { throw blocked }
                    desktopTarget = target
                    recipient = nil
                }
            }
            if case .drag(_, let end) = item.action {
                guard !covered(monitor.position(end)) else { throw SailError("拖动终点被提示栏遮挡。") }
                try SystemView.checkOwner(at: monitor.position(end), expected: expected)
            }
        } else {
            recipient = nil
        }
        guard hardwareIsIdle else { throw SailError("请先松开键盘修饰键和鼠标按键。") }
        guard let previousPosition = beforeValidation else { throw SailError("输入前缺少键鼠检查。") }
        beforeValidation = nil
        let q = SystemView.mouse
        guard hypot(previousPosition.x - q.x, previousPosition.y - q.y) < 2 else {
            throw SailError("画面核对时检测到鼠标移动，本步已取消。")
        }
        if item.reuseLinkTab, case .click(let spot,.single) = effective,
           recipient == expected.window, let bounds = verified.windowBounds,
           automaticOperation(), !driver.sustained, driver.pressedCount == 0,
           let target = BrowserTabs.link(at:monitor.position(spot),in:expected) {
            let point = monitor.position(spot)
            func stillHere() -> Bool {
                let mouse = SystemView.mouse
                return InputMoment.current?.currentAdmission != false &&
                    hypot(mouse.x - q.x,mouse.y - q.y) < 2 && !covered(point) &&
                    tabWindowIsCurrent(verified,bounds:bounds)
            }
            if try await BrowserTabs.reuse(target,focus:expected,bounds:bounds,linkAt:point,ready:stillHere) {
                return
            }
            try Task.checkCancellation()
            guard stillHere() else { throw SailError("链接所在的窗口已切换，未沿用原位置。") }
        }
        // A browser's suggestions can temporarily become the leading
        // Quartz surface while AX still has the original editor. Retain
        // only the window identity and the count of the submitted prefix.
        // Capture the original tab identities before issuing the only shortcut.
        let originalTabs = item.verifySearchTab ? await tabs(in:verified) : nil
        let opening:SystemView.WindowCreation?
        if case .key(let key) = effective, key.description == BrowserNavigation.newWindow.shortcut,
           BrowserNavigation.supports(expected.bundle), automaticOperation() {
            guard let creation = SystemView.WindowCreation(scene:verified,windows:SystemView.browserWindows(expected.process))
            else { throw SailError("未能核对浏览器原有窗口，未发送新建快捷键。") }
            opening = creation
        } else { opening = nil }
        try InputMoment.current?.checkAdmission()
        try Task.checkCancellation()
        let editorWindow: AccessibilityProbe.WindowWitness?
        var prefixUnits = 0
        var typingOverlay:UInt32?
        var needsCursorEvidence = false
        var typedUnits: [Int] = []
        if case .text(let value) = effective, automaticOperation(), sharedDisplay == monitor,
           expected.field != nil, expected.textFocus == true, expected.window != 0,
           let rect = verified.windowBounds, let owner = SystemView.foreground {
            editorWindow = AccessibilityProbe.WindowWitness(focus:expected,bounds:rect,owner:owner,trackEditor:true)
            if editorWindow != nil { typedUnits = value.map { String($0).utf16.count } }
        } else { editorWindow = nil }
        let native: InputDriver.NativeInput?
        if effective == .otherWindow {
            guard let destination = item.destinationWindow, destination == verified.otherWindow,
                  automaticOperation(), !driver.sustained, sharedDisplay == nil || sharedDisplay == monitor,
                  let peer = SystemView.sibling(of: expected, in: SystemView.windows(), on: monitor),
                  peer.id == destination else { throw SailError("另一个窗口已改变，未执行切换。") }
            native = { [self] check in
                let raised = AccessibilityProbe.raise(process: expected.process, matching: peer.bounds) {
                    guard (try? check()) != nil, hardwareIsIdle, automaticOperation(),
                          SystemView.current().0.sameWindow(as: expected),
                          let current = SystemView.sibling(of: expected, in: SystemView.windows(), on: monitor)
                    else { return false }
                    return current.id == peer.id && current.bounds == peer.bounds
                }
                guard raised else { throw SailError("没有确认窗口切换，已停止本步。") }
                return true
            }
        } else if case .click(let spot, .single) = effective, !driver.sustained, !desktop, desktopTarget == nil,
                  automaticOperation(), sharedDisplay == nil || sharedDisplay == monitor,
                  let label = ControlActivation.candidate(item, verified: verified, recipient: recipient) {
            native = { [self] check in
                let pressed = try ControlActivation.perform(label: label, at: monitor.position(spot), in: expected) {
                    try check()
                    let pointer = SystemView.mouse
                    guard automaticOperation(), hardwareIsIdle, hypot(pointer.x - q.x, pointer.y - q.y) < 2,
                          SystemView.current().0.sameWindow(as: expected)
                    else { throw SailError("操作前窗口或鼠标发生变化，已停止点击。") }
                }
                if pressed { cursorFeedback?(.activated(monitor.position(spot))) }
                if !pressed && item.requiresNativePress {
                    throw SailError("原控件已不可用，未发送坐标点击。")
                }
                return pressed
            }
        } else { native = nil }
        if item.requiresNativePress, native == nil { throw SailError("原控件已改变，未发送坐标点击。") }
        let follow = automaticOperation() && sharedDisplay == monitor && !driver.sustained
        var onArrival: (@MainActor (CGPoint) throws -> Void)?
        if follow, case .click(let spot, _) = effective, !desktop, desktopTarget == nil,
           recipient == nil || recipient == expected.window, !item.requiresNativePress {
            let point = monitor.position(spot)
            let original = ControlActivation.pointerControl(at:point,in:expected)
            if let original {
                onArrival = { position in
                    guard let actual = ControlActivation.pointerControl(at:position,in:expected),
                          CFEqual(actual,original) else { throw ObstructedTarget(reason:.unresolved) }
                }
            }
            let latest = SystemView.mouse
            guard hardwareIsIdle, hypot(latest.x-q.x,latest.y-q.y) < 2 else {
                throw SailError("核对控件时你已接管鼠标，未发送点击。")
            }
        }
        if case .scroll(let lines,let spot?) = effective, !desktop, desktopTarget == nil {
            let point = monitor.position(spot)
            let original = ScrollContainer.probe(point,in:expected)
            onArrival = { position in
                // Hover can create a preview or switch the hit-tested pane.
                let actual = ScrollContainer.probe(position,in:expected)
                if let original {
                    guard let actual, CFEqual(actual.element,original.element),
                          AccessibilityProbe.sameFrame(actual.bounds,original.bounds) else {
                        InputMoment.current?.scrollReceiver = .paneChanged
                        throw ObstructedTarget(reason:.unresolved)
                    }
                }
                try actual?.bind(InputMoment.current,monitor:monitor,window:verified.windowBounds,lines:lines)
                let rows = SystemView.windows(browser:expected.process)
                let (front,box) = SystemView.current(visibleWindows:rows)
                guard front.sameWindow(as:expected), !front.secure, box == verified.windowBounds,
                      verified.browserTitleID.map({ SystemView.browserTitleID(of:front,in:rows) == $0 }) ?? true
                else {
                    InputMoment.current?.scrollReceiver = .pageChanged
                    throw SailError("接收滚动的窗口或页面已切换，未发送滚轮。")
                }
                guard SystemView.eventWindow(at:position) == expected.window else {
                    InputMoment.current?.scrollReceiver = .covered
                    throw ObstructedTarget(reason:.covered)
                }
            }
        }
        var lastCheck = -Double.infinity
        try await driver.apply(
            effective, on: monitor, speed: speed, native: native, keepCursor:follow,
            beforeFirstPress:onArrival,
            guardInput: { [weak self] in
                try InputMoment.current?.checkAdmission()
                guard let self, readyForInput(), !IsSecureEventInputEnabled(),
                    CGDisplayBounds(monitor.id) == monitor.bounds
                else {
                    if case .scroll = effective { InputMoment.current?.scrollReceiver = .inputUnavailable }
                    throw SailError("焦点、权限或屏幕已改变，本次输入已停止。")
                }
                if let desktopTarget, let spot = effective.point {
                    let p = monitor.position(spot)
                    let current = SystemView.current(desktopOn: monitor.id).0
                    guard sharedDisplay == monitor, !covered(p), hardwareIsIdle,
                          !current.secure, !Boundary.restricted(current.bundle),
                          current.sameWindow(as: expected) || current.process == desktopTarget.process else {
                        throw SailError("桌面目标已改变，已停止操作。")
                    }
                    guard let live = try? SystemView.desktopTarget(at: p, on: monitor),
                          live.id == desktopTarget.id, live.process == desktopTarget.process else {
                        throw SailError("点击前桌面项目被遮挡，已停止。")
                    }
                    return
                }
                guard !desktop, let active = SystemView.external,
                      active.processIdentifier == expected.process, active.launchDate == expected.launched else {
                    if case .scroll = effective { InputMoment.current?.scrollReceiver = .pageChanged }
                    throw SailError("焦点已改变，本次输入已停止。")
                }
                if let target = effective.point, driver.pressedCount == 0 || driver.retained != nil {
                    let p = monitor.position(target)
                    guard hardwareIsIdle else {
                        if case .scroll = effective { InputMoment.current?.scrollReceiver = .manualInput }
                        throw SailError("正在操作键鼠，本次输入已停止。")
                    }
                    if covered(p) {
                        if case .scroll = effective {
                            InputMoment.current?.scrollReceiver = .covered
                            throw ObstructedTarget(reason:.covered)
                        }
                        throw SailError("目标位置被遮挡，已停止操作。")
                    }
                    if let recipient {
                        guard automaticOperation(), SystemView.eventWindow(at: p) == recipient else {
                            throw SailError("操作前接收窗口已改变，已停止。")
                        }
                    } else {
                        try SystemView.validateCurrentOwner(at: p, expected: expected)
                    }
                }
                let now = ProcessInfo.processInfo.systemUptime
                // Focus can move between fields of the same app. Verify
                // window and element identity before every text event.
                if case .text = item.action {
                    try Task.checkCancellation()
                } else if now - lastCheck < 0.08 {
                    return
                }
                // A successful shortcut may itself change the active tab.
                // Check its recipient only before key-down, never on release.
                let beforeKey: Bool
                if case .key = item.action { beforeKey = !lastCheck.isFinite } else { beforeKey = false }
                lastCheck = now
                // The shortcut can move focus before key-up. Key release
                // stays in the lease, then verify the resulting object below.
                if (item.verifySearchTab || opening != nil) && !beforeKey { return }
                let title = beforeKey && (previousEditor != nil || item.isBrowserShortcut(in: expected.bundle))
                    ? verified.browserTitleID : nil
                let rows = title.map { _ in SystemView.windows(browser: expected.process) }
                let (focus, rect) = SystemView.current(measureEditor:beforeKey && previousEditor != nil,visibleWindows: rows)
                guard !focus.secure else {
                    if case .scroll = effective { InputMoment.current?.scrollReceiver = .inputUnavailable }
                    throw SailError("已切入受保护输入框，停止输入。")
                }
                if beforeKey {
                    guard focus.field == expected.field, focus.textFocus == expected.textFocus else {
                        throw SailError("按键前输入焦点已切换。")
                    }
                    if let entry = previousEditor, let rows,
                       !focus.sameWindow(as:expected) || InputMoment.current?.submittingEntry != nil {
                        guard sharedDisplay == monitor, automaticOperation(), hardwareIsIdle,
                              entry.resolve(focus,windows:rows,display:monitor.id).verified,
                              entry.permits(effective,in:verified,moment:InputMoment.current,read:{
                                  self.checkEntry($0,in:expected,overlay:entry)
                              }), hardwareIsIdle, readyForInput() else {
                            throw SailError("未能核对原输入框和候选窗口，未发送按键。")
                        }
                        try InputMoment.current?.checkAdmission()
                        return
                    }
                    if let title, let rows {
                        guard rect == verified.windowBounds, SystemView.browserTitleID(of: focus, in: rows) == title else {
                            throw SailError("按键前浏览器标签页已更换，本步已取消。")
                        }
                    }
                }
                let crossed = !focus.sameWindow(as:expected)
                if crossed, prefixUnits == 0, case .text = effective, let editorWindow,
                   sharedDisplay == monitor, automaticOperation(), hardwareIsIdle,
                   let expectedPage = verified.browserTitleID {
                    let windows = SystemView.windows(browser:expected.process)
                    let actual = SystemView.current(measureEditor:true,visibleWindows:windows).0
                    guard actual.window == focus.window,
                          let host = EditorOverlay.initialTarget(actual,windows:windows,screen:monitor.bounds,
                              ownsEmptyField:{ candidate,box in
                                  candidate == expected && box == verified.windowBounds &&
                                  editorWindow.ownsInsertionPoint(in:box,units:0)
                              }), host.page == expectedPage, hardwareIsIdle, readyForInput() else {
                        throw SailError("未能核实候选列表对应的空输入框。")
                    }
                    try InputMoment.current?.checkAdmission()
                    typingOverlay = actual.window
                    return
                }
                if crossed || needsCursorEvidence || (prefixUnits > 0 && focus.field == nil) {
                    guard case .text = effective, prefixUnits > 0, let editorWindow,
                          sharedDisplay == monitor, automaticOperation(), hardwareIsIdle,
                          focus.process == expected.process, focus.bundle == expected.bundle,
                          focus.launched == expected.launched else { throw SailError("输入目标已切换，已停止后续操作。") }
                    guard focus.field == nil || focus.field == expected.field else {
                        throw SailError("输入框已切换，已保留输入进度。")
                    }
                    needsCursorEvidence = true
                    guard let original = SystemView.windows().first(where: {
                              $0.process == expected.process && $0.id == expected.window && $0.layer == 0
                          }), original.bounds.intersects(monitor.bounds),
                          editorWindow.verifies(expected,bounds:original.bounds),
                          focus.textFocus == true, focus.field == expected.field,
                          AccessibilityProbe.acceptsContinuation(expected,count:prefixUnits,window:editorWindow),
                          hardwareIsIdle, automaticOperation()
                    else { throw EditorDelay.pending }
                    if crossed { typingOverlay = focus.window }
                    needsCursorEvidence = false
                }
                if case .text = item.action,
                    focus.field != expected.field || focus.textFocus == false
                        || (expected.textFocus == true && focus.textFocus != true)
                {
                    throw SailError("输入框已切换。")
                }
            },
            progress: { count in
                if count > 0 && count <= typedUnits.count { prefixUnits += typedUnits[count-1] }
                progress(count)
            })
        if case .text(let value) = effective, let editorWindow,
           let version = InputMoment.current?.entryVersion,
           prefixUnits == value.utf16.count, sharedDisplay == monitor, automaticOperation(), hardwareIsIdle {
            let count = prefixUnits
            reader.editorOverlay = EditorOverlay(write:version,in:verified,overlay:typingOverlay,units:count,
                inspect:{ current,rect in editorWindow.insertionPoint(in:rect,units:count,observed:current) })
        }
        if let opening {
            let start = ContinuousClock.now
            for ms in [0,32,82,160,300,540,890,1300] {
                if ms > 0 { try await Task.sleep(until:start.advanced(by:.milliseconds(ms)),clock:.continuous) }
                try Task.checkCancellation()
                guard hardwareIsIdle, automaticOperation(), readyForInput(),
                      sharedDisplay == nil || sharedDisplay == monitor, !IsSecureEventInputEnabled(),
                      let app = SystemView.external, app.processIdentifier == expected.process,
                      app.launchDate == expected.launched else { break }
                let (front,bounds) = SystemView.current()
                guard !front.secure, front.process == expected.process else { break }
                if opening.accepts(front,bounds:bounds,focused:{ box in
                    AccessibilityProbe.WindowWitness(focus:front,bounds:box,owner:app)?.isDocumentWindow == true
                }), SystemView.current().0.sameWindow(as:front), hardwareIsIdle {
                    InputMoment.current?.createdWindow = front.window
                    return
                }
            }
            throw SailError("已发出新建窗口快捷键，未确认新窗口。已停止后续输入，没有重复新建。")
        }
        if item.verifySearchTab, case .key(let command) = effective, command.description == BrowserNavigation.newTab.shortcut {
            // Wait only for this navigation, not a global screen change.
            // A refused shortcut cannot fall through into typing on the old tab.
            let started = ContinuousClock.now
            var checkedRoster = false
            var proof:String?
            var cause = "missingEvidence"
            defer {
                _ = (proof,cause)
            }
            for delay in [0,24,60,125,240,420,690,980] {
                if delay > 0 { try await Task.sleep(until:started.advanced(by:.milliseconds(delay)),clock:.continuous) }
                try Task.checkCancellation()
                let rows = SystemView.windows(browser:expected.process)
                let (front,rect) = SystemView.current(visibleWindows:rows)
                guard !front.secure, front.process == expected.process, front.launched == expected.launched,
                      front.bundle == expected.bundle, hardwareIsIdle, automaticOperation(),
                      sharedDisplay == nil || sharedDisplay == monitor else { cause = "interrupted"; break }
                guard front.sameWindow(as:expected), let rect, let original = verified.windowBounds,
                      AccessibilityProbe.sameFrame(rect,original) else { cause = "window"; continue }
                cause = "missingEvidence"
                if BrowserTabs.vacant(front,bounds:rect) {
                    proof = "vacant"
                } else if let originalTabs, !checkedRoster || delay >= 420 {
                    checkedRoster = true
                    let after = await Task.detached(priority:.userInitiated) {
                        BrowserTabs.roster(front,bounds:rect)
                    }.value
                    try Task.checkCancellation()
                    if after?.provesNewSelection(after:originalTabs) == true { proof = "inserted" }
                    else if let after, after != originalTabs { cause = "selection"; break }
                } else if originalTabs == nil, let prior = verified.browserTitleID,
                          let now = SystemView.browserTitleID(of:front,in:rows), prior != now,
                          front.textFocus == true, AccessibilityProbe.insertionAtEnd(ofUTF16:0,expected:front) {
                    proof = "emptyAddress"
                }
                if proof != nil {
                    let current = SystemView.current().0
                    guard current.sameWindow(as:front), !current.secure, hardwareIsIdle, automaticOperation(),
                          current.field == front.field else { proof = nil; cause = "focus"; continue }

                    return
                }
            }
            throw SailError("未确认搜索标签页已打开，已保留原页面并停止后续输入。")
        }
        if let destination = item.destinationWindow, effective == .otherWindow {
            // Never request a second AXRaise to compensate for a late frame.
            for delay in [0, 25, 50, 100, 150] {
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                try Task.checkCancellation()
                let front = SystemView.current().0
                guard front.process == expected.process, front.launched == expected.launched, !front.secure else { break }
                if front.window == destination { return }
                if !front.sameWindow(as: expected) { break }
            }
            throw SailError("未确认目标窗口已到前台，已停止后续输入。")
        }
    }
}

extension MacSurface: BrowserTabRouting {
    package func tabs(in scene:Snapshot) async -> BrowserTabRoster? {
        guard let bounds = scene.windowBounds, tabWindowIsCurrent(scene,bounds:bounds) else { return nil }
        let focus = scene.focus
        let group = await Task.detached(priority:.userInitiated) { BrowserTabs.roster(focus,bounds:bounds) }.value
        guard !Task.isCancelled, tabWindowIsCurrent(scene,bounds:bounds) else { return nil }
        return group
    }

    package func isEmptyBrowserTab(_ scene:Snapshot) -> Bool {
        guard let bounds = scene.windowBounds, tabWindowIsCurrent(scene,bounds:bounds) else { return false }
        return BrowserTabs.vacant(scene.focus,bounds:bounds)
    }

    private func tabWindowIsCurrent(_ scene:Snapshot, bounds:CGRect) -> Bool {
        let focus = scene.focus
        guard automaticOperation(), readyForInput(), hardwareIsIdle, !driver.sustained,
              !IsSecureEventInputEnabled(), !focus.secure,
              sharedDisplay == nil || sharedDisplay == scene.monitor,
              let app = SystemView.external, app.processIdentifier == focus.process,
              app.bundleIdentifier == focus.bundle, app.launchDate == focus.launched,
              let row = SystemView.frontWindow(process:focus.process,windows:SystemView.windows())
        else { return false }
        return row.id == focus.window && row.bounds == bounds
    }

    package var frontSearchBrowser: BrowserSearch.Browser? {
        guard let front = SystemView.external, !IsSecureEventInputEnabled(),
              let browser = BrowserSearch.Browser.identified(by:front.bundleIdentifier ?? ""),
              let window = SystemView.frontWindow(process:front.processIdentifier,windows:SystemView.windows()),
              sharedDisplay?.bounds.intersects(window.bounds) != false else { return nil }
        return browser
    }

    private func browse(_ destination:BrowserDestination, with browser:BrowserSearch.Browser,
                        in scene:Snapshot) async throws -> NSRunningApplication {
        let focus = scene.focus
        if automaticOperation(), readyForInput(), !driver.sustained,
           sharedDisplay == nil || sharedDisplay == scene.monitor,
           let bounds = scene.windowBounds, bounds.intersects(scene.monitor.bounds),
           BrowserNavigation.supports(focus.bundle), (browserIsFrontmost(browser) || destination.isDirectVisit),
           let owner = SystemView.foreground, owner.processIdentifier == focus.process {
            func current() -> Bool {
                InputMoment.current?.currentAdmission != false && tabWindowIsCurrent(scene,bounds:bounds)
            }
            if try await BrowserTabs.reuse(destination,focus:focus,bounds:bounds,ready:current) {
                return owner
            }
            try Task.checkCancellation()
            guard current() else { throw SailError("浏览器窗口已切换，未打开新页面。") }
        }
        // Hand off a destination, never type a query into an occupied tab.
        return try await Applications.browse(destination.url,with:browser)
    }
}

extension MacSurface: TargetTextReading {
    public func readTarget(near point: Spot, in scene: Snapshot) async throws -> [WordBox] {
        guard let image = scene.image, point.valid, !scene.focus.secure, !Boundary.restricted(scene.focus.bundle)
        else { throw SailError("无法核对点按区域。") }
        let height = Double(image.height)
        let extent = min(height, max(220, ceil(height * 0.2)))
        let top = max(0, min(height - extent, floor(height * point.y - extent / 2)))
        guard extent < height, let band = image.cropping(to:CGRect(x:0,y:top,width:Double(image.width),height:extent))
        else { return try await readLabels(in:scene) }
        let words = try await TextVision.readFrame(band)
        return words.map { word in
            let area = word.area
            return WordBox(word.text, Patch(area.x,(top + area.y * extent) / height,area.w,area.h * extent / height),
                           requiresReview:word.requiresReview)
        }
    }

    public func readLabels(in scene: Snapshot) async throws -> [WordBox] {
        guard let image = scene.image, !scene.focus.secure, !Boundary.restricted(scene.focus.bundle)
        else { throw SailError("无法在本机核对当前画面。") }
        return try await reader.labels(image,monitor:scene.monitor,focus:scene.focus,
                                       bounds:scene.windowBounds,title:scene.browserTitleID)
    }
}

extension MacSurface: NamedControlChecking {
    package func ownsLaunch(_ name:String, in scene:Snapshot) -> Bool {
        guard let opening = lastOpening, opening.name == name, !opening.owner.isTerminated,
              opening.owner.processIdentifier == scene.focus.process,
              opening.owner.bundleIdentifier == scene.focus.bundle,
              sharedDisplay == scene.monitor, automaticOperation(), !scene.focus.secure,
              !Boundary.restricted(scene.focus.bundle) else { return false }
        return SystemView.foreground?.processIdentifier == scene.focus.process
    }

    package func supportsPress(_ name:String, at point:Spot, in scene:Snapshot) async -> Bool {
        guard automaticOperation(), sharedDisplay == scene.monitor, !driver.sustained,
              !scene.focus.secure, !scene.focus.isDesktop, !Boundary.restricted(scene.focus.bundle),
              scene.focus.process != SystemView.thisPID, SystemView.canControl(),
              SystemView.foreground?.processIdentifier == scene.focus.process else { return false }
        guard await ControlActivation.matches(name,at:scene.monitor.position(point),in:scene.focus)
        else { return false }
        return !Task.isCancelled && automaticOperation() && sharedDisplay == scene.monitor && !driver.sustained
            && SystemView.foreground?.processIdentifier == scene.focus.process
    }
}

extension MacSurface: WindowReturning {
    public func bookmark(for focus: Focus) -> WindowBookmark? {
        guard !focus.secure, !Boundary.restricted(focus.bundle), focus.process > 0, focus.window != 0,
            SystemView.canControl(), focus.process != SystemView.thisPID,
            let owner = SystemView.foreground, owner.processIdentifier == focus.process,
            let top = SystemView.frontWindow(process: focus.process, windows: SystemView.windows()),
            top.id == focus.window,
            let witness = AccessibilityProbe.WindowWitness(focus: focus, bounds: top.bounds, owner: owner),
            SystemView.current().0.sameWindow(as: focus), witness.isFront()
        else { return nil }
        return { [weak self] requested in
            guard let self, requested.sameWindow(as: focus) else { throw SailError("原窗口的记录已失效。") }
            try await self.returnToWindow(requested, witness: witness)
        }
    }

    /// A request to return may only raise an existing window in the original process.
    /// A second instance, a replacement document and a minimized window are never substitutes.
    public func returnToWindow(_ focus: Focus) async throws {
        try await returnToWindow(focus, witness: nil)
    }
    private func returnToWindow(_ focus: Focus, witness: AccessibilityProbe.WindowWitness?) async throws {
        try Task.checkCancellation()
        let unavailable = SailError("找不到原来的「\(focus.application)」窗口。请先显示原窗口，再选择这个暂存任务。")
        guard !focus.secure, !Boundary.restricted(focus.bundle), focus.process > 0, focus.window != 0,
            focus.process != SystemView.thisPID,
            let application = NSRunningApplication(processIdentifier: focus.process),
            application.bundleIdentifier == focus.bundle, !application.isTerminated,
            application.launchDate == focus.launched
        else { throw unavailable }
        let visible = SystemView.windows().filter { $0.layer == 0 && $0.process == focus.process }
        guard let target = visible.first(where: { $0.id == focus.window }) else { throw unavailable }
        guard witness?.verifies(focus, bounds: target.bounds) != false else { throw unavailable }
        if SystemView.current().0.sameWindow(as: focus) {
            guard witness?.isFront() != false else { throw unavailable }
            return
        }
        guard SystemView.canControl(), readyForInput() else { throw unavailable }
        try Task.checkCancellation()
        if visible.first?.id != focus.window {
            if let witness {
                guard witness.raise(focus, bounds: target.bounds) else { throw unavailable }
            } else {
                guard visible.filter({ AccessibilityProbe.sameFrame($0.bounds, target.bounds) }).count == 1,
                    AccessibilityProbe.raise(process: focus.process, matching: target.bounds)
                else { throw unavailable }
            }
        }
        try Task.checkCancellation()
        if SystemView.foreground?.processIdentifier != focus.process {
            guard application.activate(options: []) else { throw unavailable }
            try await Applications.waitForFront(application)
        }
        for _ in 0..<8 {
            try Task.checkCancellation()
            let front = SystemView.current().0
            guard !front.secure, front.process == focus.process else { throw unavailable }
            if front.sameWindow(as: focus), witness?.isFront() != false { return }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw unavailable
    }
}

extension MacSurface: ShortRangeChecking {
    public func confirmsShortRange(_ literal: String, in focus: Focus) -> Bool {
        checksShortRanges && AccessibilityProbe.matchesShortRange(literal, expected: focus)
    }
    public func seesDifferentPrint(in scene: Snapshot, reported: WordBox) async throws -> Bool {
        try await TextVision.printConflict(scene, reported: reported)
    }
    public func prepareForShortDraft() { TextVision.prepareForShortDraft() }
    public func readShortDraft(in scene: Snapshot, units: Int) async throws -> [WordBox] {
        try await TextVision.inspectEditor(in: scene, verifiedUTF16: units, brief: true)
    }
    public func rereadDecoratedEditor(in scene: Snapshot, verifiedUTF16 length: Int) async throws -> [WordBox] {
        return try await TextVision.inspectEditor(in: scene, verifiedUTF16: length, trailingSymbol: true)
    }
    public func rereadEditor(in scene: Snapshot, verifiedUTF16 length: Int) async throws -> [WordBox] {
        try await TextVision.inspectEditor(in: scene, verifiedUTF16: length)
    }
    public func insertionAtEnd(ofUTF16 count: Int, in focus: Focus) -> Bool {
        guard focus.process != SystemView.thisPID,
            SystemView.foreground?.processIdentifier == focus.process,
            AccessibilityProbe.insertionAtEnd(ofUTF16: count, expected: focus)
        else { return false }
        let (now, _) = SystemView.current()
        guard !now.secure, now.field == focus.field else { return false }
        if now.sameWindow(as:focus) { return true }
        guard count == 0, let sharedDisplay, automaticOperation(), hardwareIsIdle else { return false }
        let rows = SystemView.windows(browser:focus.process)
        let current = SystemView.current(measureEditor:true,visibleWindows:rows).0
        return EditorOverlay.initialTarget(current,windows:rows,screen:sharedDisplay.bounds)?.focus == focus
    }
}
