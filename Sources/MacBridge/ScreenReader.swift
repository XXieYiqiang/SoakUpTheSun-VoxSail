import AppKit
import CoreML
import CoreText
import CryptoKit
import SailCore
import ScreenCaptureKit
import Vision

public enum TextVision {
    /// A small, generated bilingual card triggers the same local Vision language path as real work.
    /// This has no dependency on screen capture and may finish while the user is reading the dashboard.
    private static let warmTask: Task<Int, Never> = Task.detached(priority: .utility) {
        let start = ProcessInfo.processInfo.systemUptime
        guard let image = warmCard(), let found = try? read(image), !found.isEmpty else { return -1 }
        return Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
    }
    static func warmCard() -> CGImage? {
        guard
            let context = CGContext(
                data: nil, width: 720, height: 192, bitsPerComponent: 8, bytesPerRow: 2880,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 720, height: 192))
        let font = CTFontCreateWithName("PingFangSC-Medium" as CFString, 48, nil)
        let words = NSAttributedString(
            string: "声帆   VoxSail   就绪",
            attributes: [
                .init(kCTFontAttributeName as String): font,
                .init(kCTForegroundColorAttributeName as String): CGColor(gray: 0.08, alpha: 1),
            ])
        context.textPosition = CGPoint(x: 52, y: 76)
        CTLineDraw(CTLineCreateWithAttributedString(words), context)
        return context.makeImage()
    }
    @discardableResult public static func warmUp() -> Task<Int, Never> { warmTask }

    /// Recognition runs entirely through Vision. Convert Vision's lower-left boxes exactly once.
    public enum Pass: String, CaseIterable, Sendable { case standard, latin, contextual, quick }

    // Choose one recognizer for the complete read. Do not combine letters
    // from different revisions. The fast English-only pass keeps the system
    // implementation and is never substituted for a Chinese read.
    static let documentLanguages = ["zh-Hans", "en-US", "zh-Hant"]
    static func supportsDocumentRead(revisions: IndexSet, languages: [String]) -> Bool {
        revisions.contains(VNRecognizeTextRequestRevision2) && Set(documentLanguages).isSubset(of: Set(languages))
    }
    public static let documentRevision: Int = {
        let trial = VNRecognizeTextRequest()
        let automatic = trial.revision
        #if VOX_SYSTEM_TEXT_STUDY
            return automatic
        #else
            let installed = VNRecognizeTextRequest.supportedRevisions
            guard installed.contains(VNRecognizeTextRequestRevision2) else { return automatic }
            trial.revision = VNRecognizeTextRequestRevision2
            trial.recognitionLevel = .accurate
            guard let available = try? trial.supportedRecognitionLanguages(),
                supportsDocumentRead(revisions: installed, languages: available)
            else { return automatic }
            return trial.revision
        #endif
    }()
    /// Tie the lifetime of a detached frame reader to its caller. A retired
    /// window must not hold a fallback worker or return data to a new task.
    public static func readFrame(_ image: CGImage) async throws -> [WordBox] {
        try await readFrame(image) {
            // Detect candidate boxes on the immutable image while Vision
            // reads it. Both OCR passes still go through the same lock.
            async let layout = rowLayout(image)
            let words = try readSingle(image)
            return try await crosscheckRows(words, image: image, layout: layout)
        }
    }
    // The isolated test harness can supply a blocked reader here. Production
    // callers always use the same standard pass and row checks in each process.
    package static func readFrame(
        _ image: CGImage, primary: @escaping @Sendable () async throws -> [WordBox]
    ) async throws -> [WordBox] {
        try Task.checkCancellation()
        let standby = RecognitionStartup.standby(for: image)
        let result = try await FrameRead.run(
            limit: standby == nil ? 55_000 : RecognitionStartup.readDeadline,
            primary: primary, standby: standby)
        try Task.checkCancellation()
        return result
    }

    public static func read(_ image: CGImage, pass: Pass = .standard) throws -> [WordBox] {
        let first = try readSingle(image, pass: pass)
        guard pass == .standard else { return first }
        return try crosscheckRows(first, image: image)
    }
    public static func readSingle(_ image: CGImage, pass: Pass = .standard) throws -> [WordBox] {
        try Task.checkCancellation()
        _ = RecognitionStartup.probe
        return try resilientRead(image, recover: { try RecognitionStartup.recover($0, pass: pass) }) {
            frame, routing in try recognize(frame, pass: pass, routing: routing)
        }
    }

    enum Routing: Sendable { case system, cpuIfAvailable }

    /// Some Vision builds intermittently fail to map a window surface, even
    /// on the first retry. Re-render the same immutable pixels into a compact
    /// CPU buffer for a final attempt, switching away from unavailable
    /// accelerators when supported. Never capture a new window here.
    static func resilientRead(
        _ image: CGImage, recover: ((CGImage) throws -> [WordBox]?)? = nil,
        recognize: (CGImage, Routing) throws -> [WordBox]
    ) throws -> [WordBox] {
        for attempt in 0...2 {
            try Task.checkCancellation()
            let frame: CGImage
            if attempt == 2 {
                let width = image.width
                let height = image.height
                guard width > 0, height > 0, width <= 24_000_000 / height,
                    let bitmap = CGContext(
                        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { break }
                bitmap.interpolationQuality = .none
                bitmap.setBlendMode(.copy)
                bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                guard let copy = bitmap.makeImage() else { break }
                frame = copy
            } else {
                frame = image
            }
            do {
                try Task.checkCancellation()
                let words = try autoreleasepool {
                    try recognize(frame, attempt == 2 ? .cpuIfAvailable : .system)
                }
                try Task.checkCancellation()
                return words
            } catch is CancellationError { throw CancellationError() } catch {
                try Task.checkCancellation()
                if attempt == 2 {
                    let code = (error as NSError).code
                    if code == 1, let recover {
                        do {
                            if let result = try recover(image) {
                                try Task.checkCancellation()
                                return result
                            }
                        } catch is CancellationError { throw CancellationError() } catch {
                            try Task.checkCancellation()
                        }
                    }
                    let advice =
                        code == 1
                        ? "请检查磁盘可用空间，重新打开声帆，在「本机实测」中验证。"
                        : "请核对画面后重试。"
                    throw SailError("本机文字识别暂时不可用（\(image.width) × \(image.height)，错误 \(code)）。" + advice)
                }
            }
        }
        throw SailError("无法准备文字识别画面，请缩小范围后重试。")
    }
    // Initializing the same recognizer on the default and CPU paths in
    // parallel can leave one of the requests without a usable engine.
    // Only the synchronous Vision request is serialized. Image conversion,
    // screen capture, inference and cancellation never need this lock.
    private static let recognition = NSLock()
    static func recognize(_ image: CGImage, pass: Pass, routing: Routing) throws -> [WordBox] {
        try Task.checkCancellation()
        while !recognition.lock(before: Date(timeIntervalSinceNow: 0.04)) {
            try Task.checkCancellation()
        }
        defer { recognition.unlock() }
        try Task.checkCancellation()
        let task = VNRecognizeTextRequest()
        if pass != .quick { task.revision = documentRevision }
        task.recognitionLevel = pass == .quick ? .fast : .accurate
        task.usesLanguageCorrection = pass == .contextual
        task.recognitionLanguages = pass == .quick || pass == .latin ? ["en-US"] : documentLanguages
        task.minimumTextHeight = 0.004
        if routing == .cpuIfAvailable, let stages = try? task.supportedComputeStageDevices {
            for (stage, devices) in stages {
                for case .cpu(let cpu) in devices {
                    task.setComputeDevice(.cpu(cpu), for: stage)
                    break
                }
            }
        }
        try Task.checkCancellation()
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        try handler.perform([task])
        try Task.checkCancellation()
        let words = (task.results ?? []).compactMap { observation -> WordBox? in
            guard let candidate = observation.topCandidates(1).first, candidate.confidence >= 0.26,
                !candidate.string.trimmed.isEmpty
            else { return nil }
            let b = observation.boundingBox.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !b.isEmpty else { return nil }
            let patch = Patch(b.minX, 1 - b.maxY, b.width, b.height)
            guard patch.valid else { return nil }
            return WordBox(candidate.string, patch)
        }
        return Array(words.prefix(700))
    }
}

/// The reduced luminance grid is appropriate for settling, but it can miss a
/// color-only change or a single glyph. Reuse OCR only for identical full pixel data.
struct FrameSignature: Equatable, Sendable {
    let width: Int
    let height: Int
    let stride: Int
    let format: UInt32
    let colorSpace: String
    let digest: Data
    init?(_ image: CGImage) {
        guard let data = image.dataProvider?.data else { return nil }
        width = image.width
        height = image.height
        stride = image.bytesPerRow
        format = image.bitmapInfo.rawValue
        colorSpace = (image.colorSpace?.name as String?) ?? ""
        digest = Data(SHA256.hash(data: data as Data))
    }
}

@MainActor final class ScreenReader {
    var frameRate = 0
    var adaptiveFrameRate = false
    var strict = false
    var address: BrowserAddress?
    var speechStarted:TimeInterval?
    private let pump = FramePump()
    func activeBurstRate(for display: UInt32) -> Int? {
        adaptiveFrameRate && frameRate > 0 ? pump.activeBurstRate(for: display) : nil
    }
    private var captureFocus: Focus?
    private var captureTitle: Int?
    private var filter:
        (id: UInt32, frame: CGRect, content: SCContentFilter, time: TimeInterval, privateApps: Set<pid_t>)?
    private var cached: (until: ContinuousClock.Instant, monitor: Monitor, focus: Focus,
                         signature: FrameSignature, words: [WordBox])?
    private var generation = 0
    private var expiry: Task<Void, Never>?

    func clear() {
        generation &+= 1
        address = nil
        pump.clear()
        captureFocus = nil
        captureTitle = nil
        strict = false
        filter = nil
        expiry?.cancel()
        expiry = nil
        cached = nil
    }

    private func check(_ ticket: Int) throws {
        try Task.checkCancellation()
        guard generation == ticket else { throw CancellationError() }
    }

    func words(in image: CGImage, monitor: Monitor, focus: Focus,
               recognize: (CGImage) async throws -> [WordBox] = TextVision.readFrame) async throws -> [WordBox] {
        try Task.checkCancellation()
        let ticket = generation
        // With no matching window there is nothing to reuse. Hash these
        // immutable pixels alongside OCR, never ahead of it on the main actor.
        async let fingerprint = FrameSignature(image)
        if let cache = cached, cache.focus == focus, cache.monitor == monitor, .now < cache.until {
            let key = await fingerprint
            try check(ticket)
            if cache.signature == key, .now < cache.until { return cache.words }
        }
        let result = try await recognize(image)
        let key = await fingerprint
        try check(ticket)
        if let key {
            let until = ContinuousClock.now.advanced(by: .milliseconds(2500))
            cached = (until, monitor, focus, key, result)
            expiry?.cancel()
            expiry = Task { [weak self] in
                do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
                guard !Task.isCancelled else { return }
                self?.cached = nil
            }
        }
        return result
    }

    private func excludingSelf(_ monitor: Monitor) async throws -> SCContentFilter {
        let now = ProcessInfo.processInfo.systemUptime
        let privateApps = Set(
            NSWorkspace.shared.runningApplications.compactMap { app -> pid_t? in
                Boundary.restricted(app.bundleIdentifier ?? "") ? app.processIdentifier : nil
            })
        if let cache = filter, cache.id == monitor.id, cache.frame == monitor.bounds, now - cache.time < 2.5,
            cache.privateApps == privateApps
        {
            return cache.content
        }
        pump.clear()
        let ticket = generation
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try check(ticket)
        guard let display = content.displays.first(where: { $0.displayID == monitor.id }) else {
            throw SailError("这块屏幕已断开，请重新选择。")
        }
        let mine = content.applications.filter { $0.processID == SystemView.thisPID }
        let shielded = content.applications.filter { Boundary.restricted($0.bundleIdentifier) }
        let f: SCContentFilter
        if mine.isEmpty {
            let secure = Set(shielded.map(\.processID))
            let own = content.windows.filter {
                guard let process = $0.owningApplication?.processID else { return false }
                return process == SystemView.thisPID || secure.contains(process)
            }
            f = SCContentFilter(display: display, excludingWindows: own)
        } else {
            f = SCContentFilter(display: display, excludingApplications: mine + shielded, exceptingWindows: [])
            filter = (monitor.id, monitor.bounds, f, now, privateApps)
        }
        return f
    }

    enum FrameDecision: Equatable {
        case useLatest, recapture, stop
    }

    // A focus ring, suggestions or a resizing search box are normal while a
    // page reacts. The final input check still compares the intended field.
    static func reconcile(
        _ front: Focus, _ after: Focus, original: CGRect?, current: CGRect?,
        need: CaptureNeed, adaptive: Bool, sameDisplays: Bool
    ) -> FrameDecision {
        guard sameDisplays, !front.secure, !after.secure, !Boundary.restricted(after.bundle),
              front.process == after.process, front.launched == after.launched, front.bundle == after.bundle
        else { return .stop }
        let sameScene = front.sameWindow(as: after) && original == current
        let sameField = front.field == after.field && front.editorArea == after.editorArea
        if sameScene && sameField { return .useLatest }
        guard adaptive else { return .stop }
        // Never pair OCR from a previous editor or pixels from an old window
        // with a new one. Refresh locally without another planning request.
        if !sameScene || (need == .words && !sameField) { return .recapture }
        return .useLatest
    }

    func read(_ need: CaptureNeed, displayID: UInt32?, adaptive: Bool = false, allowDesktop: Bool = false,
              requireFresh: Bool = false) async throws -> Snapshot {
        try await capture(need, displayID: displayID, adaptive: adaptive, allowDesktop: allowDesktop && displayID != nil,
                          requireFresh: requireFresh, retry: nil)
    }

    private func capture(_ need: CaptureNeed, displayID: UInt32?, adaptive: Bool, allowDesktop: Bool,
                         requireFresh: Bool, retry: Focus?) async throws -> Snapshot {
        try Task.checkCancellation()
        let monitors = SystemView.monitors()
        let browser: pid_t?
        if (adaptive && need != .metadata) || address != nil, let app = SystemView.external,
           BrowserNavigation.supports(app.bundleIdentifier ?? "") {
            browser = app.processIdentifier
        } else { browser = nil }
        let initialWindows = browser.map { SystemView.windows(browser: $0) }
        let (front, rect) = SystemView.current(measureEditor: need != .metadata, desktopOn: allowDesktop ? displayID : nil,
                                               visibleWindows: initialWindows, address: address)
        let initialTitle = initialWindows.flatMap { SystemView.browserTitleID(of: front, in: $0) }
        if let retry, !front.sameWindow(as: retry) { throw SailError("窗口仍在切换，已放弃旧画面。") }
        let mouse = SystemView.mouse
        let chosen =
            displayID.map { id in monitors.first(where: { $0.id == id }) }
            ?? Monitor.best(in: monitors, for: rect, pointer: mouse)
        guard let monitor = chosen else { throw SailError("未找到指定显示器，请检查显示器设置。") }
        let pointer = monitor.bounds.contains(mouse) ? monitor.normalized(mouse) : nil
        if need == .metadata {
            return Snapshot(monitor: monitor, monitors: monitors, focus: front, mouse: pointer, windowBounds: rect)
        }
        guard SystemView.canReadScreen() else { throw SailError("缺少屏幕录制权限。请在声帆的「权限」页面开启，然后重新打开应用。") }
        guard front.process > 0, front.process != SystemView.thisPID || front.isDesktop else { throw SailError("请切换到要操作的应用后再试。") }
        guard !front.secure, !Boundary.restricted(front.bundle) else { throw SailError("当前窗口受保护。请移开密码框或切换应用。") }
        if let captureFocus, !front.sameWindow(as: captureFocus) { pump.clear() }
        // Tab changes do not change the WindowServer ID. Never bind a
        // cached frame from the old page to the new title.
        let changedPage = captureFocus != nil && captureTitle != initialTitle
        captureFocus = front
        captureTitle = initialTitle
        let liveCheck = requireFresh || strict || retry != nil || changedPage
        let speechBoundary = speechStarted
        let earliestFrame = changedPage ? ProcessInfo.processInfo.systemUptime : speechBoundary
        // A settling probe must not consume the pending pre-input check.
        if !requireFresh { strict = false }
        let ticket = generation
        let f = try await excludingSelf(monitor)
        try check(ticket)
        let config = SCStreamConfiguration()
        let scale = min(Double(f.pointPixelScale), 2880 / max(monitor.bounds.width, monitor.bounds.height))
        config.width = Int((monitor.bounds.width * scale).rounded())
        config.height = Int((monitor.bounds.height * scale).rounded())
        config.showsCursor = false
        config.capturesAudio = false
        config.scalesToFit = true
        let shot: CGImage
        do {
            if frameRate > 0 {
                shot = try await pump.read(f, config:config, fps:frameRate, verify:liveCheck, after:earliestFrame,
                                           adaptiveDisplay: adaptiveFrameRate ? monitor.id : nil)
            } else {
                shot = try await SCScreenshotManager.captureImage(contentFilter: f, configuration: config)
            }
            try check(ticket)
            if speechBoundary == speechStarted { speechStarted = nil }
        } catch is CancellationError { throw CancellationError() } catch {
            try check(ticket)
            pump.clear()
            filter = nil
            throw SailError("没有取得屏幕画面。请检查录屏权限和显示器连接。")
        }
        guard let sample = await Task.detached(priority: .userInitiated, operation: { Luma(image: shot) }).value else {
            throw SailError("读取屏幕像素失败。")
        }
        try check(ticket)
        let words = need == .words ? try await self.words(in: shot, monitor: monitor, focus: front) : []
        try check(ticket)
        let windows = SystemView.windows(browser: browser)
        let (after, newRect) = SystemView.current(measureEditor: true, desktopOn: allowDesktop ? displayID : nil,
                                                  visibleWindows: windows, address: address)
        let sameDisplays = monitors == SystemView.monitors()
        switch Self.reconcile(front, after, original: rect, current: newRect, need: need,
                              adaptive: adaptive, sameDisplays: sameDisplays) {
        case .useLatest: break
        case .recapture where retry == nil:
            return try await capture(need, displayID: monitor.id, adaptive: adaptive, allowDesktop: allowDesktop,
                                     requireFresh: requireFresh, retry: after)
        case .recapture, .stop:
            clear()
            if !sameDisplays { throw SailError("显示器布局已改变，请重新选择共享屏幕。") }
            if after.secure || Boundary.restricted(after.bundle) { throw SailError("当前窗口受保护，已停止读取。") }
            if !front.sameWindow(as: after) || rect != newRect { throw SailError("前台窗口已切换，已放弃旧画面。") }
            throw SailError("输入框仍在切换，未向新位置输入。")
        }
        var result = Snapshot(
            monitor: monitor, monitors: monitors, focus: after, image: shot, sample: sample, words: words,
            mouse: pointer, windowBounds: rect)
        if adaptive { result.otherWindow = SystemView.sibling(of: after, in: windows, on: monitor)?.id }
        if let initialTitle, initialTitle == SystemView.browserTitleID(of: after, in: windows) {
            result.browserTitleID = initialTitle
        }
        return result
    }
}
