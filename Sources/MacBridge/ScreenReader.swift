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
        try await readFrame(image, primary: { try read(image) })
    }
    // The isolated test harness can supply a blocked reader here. Production
    // callers always use the same standard pass and row checks in each process.
    package static func readFrame(
        _ image: CGImage, primary: @escaping @Sendable () throws -> [WordBox]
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

/// A preview is useful for a new plan only while it is still the current
/// image of the same document. This proof expires at the next input.
struct PlanningSample {
    let frame:Snapshot
    let captured:TimeInterval

    func matches(boundary:TimeInterval, started:TimeInterval, now:TimeInterval, display:Monitor,
                 screens:[Monitor], focus:Focus, bounds:CGRect?, title:Int?, mouse:Spot?) -> Bool {
        guard captured > boundary, captured <= started, now >= started, now - captured <= 0.125,
              !focus.isDesktop, !focus.secure, focus.window != 0, !Boundary.restricted(focus.bundle),
              frame.focus == focus, frame.windowBounds == bounds, bounds != nil,
              frame.monitor == display, frame.monitors == screens,
              frame.image != nil, frame.sample != nil, frame.mouse == mouse,
              frame.browserTitleID == title else { return false }
        return title != nil || !BrowserNavigation.supports(focus.bundle)
    }
}

/// Revalidating a filter does not require stopping an identical stream.
/// Match the real protected processes as well as the reported exclusions.
struct ScreenScope:Equatable {
    static let maximumAge:TimeInterval = 2.5
    struct Process:Hashable {
        let id:pid_t
        let bundle:String
        let launched:Date?
    }
    let id:UInt32
    let frame:CGRect
    let scale:Float
    let apps:Set<Process>
    let covered:Set<pid_t>
    let constrained:Bool

    func renews(_ prior:Self) -> Bool {
        self == prior && apps.allSatisfy { $0.launched != nil } && covered == Set(apps.map(\.id))
    }

    func permitsTransfer(to monitor:Monitor, protected:Set<Process>, age:TimeInterval) -> Bool {
        id == monitor.id && frame == monitor.bounds && scale.isFinite && scale > 0 &&
            (0..<Self.maximumAge).contains(age) && apps == protected &&
            apps.allSatisfy { $0.launched != nil } && covered == Set(protected.map(\.id))
    }

    static func dimensions(_ frame:CGRect, scale pixels:Float) -> (width:Int,height:Int) {
        let scale = min(Double(pixels),2880 / max(frame.width,frame.height))
        return (Int((frame.width * scale).rounded()),Int((frame.height * scale).rounded()))
    }
}

@MainActor final class ScreenReader {
    private let media:Bool
    var editorOverlay:EditorOverlay?
    private func sample(display:UInt32?, browser:pid_t?) async throws
        -> (focus:Focus,bounds:CGRect?,windows:[SystemView.VisibleWindow],write:UUID?) {
        let lease = editorOverlay?.version
        let raw = try await SystemView.sample(desktopOn:display,browser:browser)
        let unbound = (raw.focus,raw.bounds,raw.windows,nil as UUID?)
        guard !media, editorOverlay?.version == lease else { return unbound }
        guard let entry = editorOverlay else {
            guard let display, browser == raw.focus.process,
                  let target = EditorOverlay.initialTarget(raw.focus,windows:raw.windows,screen:CGDisplayBounds(display))
            else { return unbound }
            return (target.focus,target.bounds,raw.windows,nil)
        }
        // A capture without a browser/display identity cannot authenticate
        // an editor. It also has no authority to discard another capture's write.
        guard let browser, let display else { return unbound }
        var current = raw
        var measured:(Focus,CGRect)?
        func inspect() -> EditorOverlay.Resolution {
            entry.resolve(current.focus,windows:current.windows,display:display,measured:{ measured = ($0,$1) })
        }
        var result = inspect()
        if result.transient, browser == entry.owner.process {
            // Quartz and AX sample independently while a completion panel opens.
            // Retry only a missing observation, never a different target.
            try await Task.sleep(for:.milliseconds(32))
            try Task.checkCancellation()
            current = try await SystemView.sample(desktopOn:display,browser:browser)
            guard editorOverlay?.version == lease else { return (current.focus,current.bounds,current.windows,nil) }
            result = inspect()
        }
        guard browser == entry.owner.process, result.verified, let measured else {
            if !result.transient { editorOverlay = nil }
            return (current.focus,current.bounds,current.windows,nil)
        }
        return (measured.0,measured.1,current.windows,entry.version)
    }
    private var planningBoundary:TimeInterval = 0
    func invalidatePlanningFrames() {
        resetLabels()
        planningBoundary = max(planningBoundary,ProcessInfo.processInfo.systemUptime)
    }
    // A single post-action check does not retire the lower bound: idle
    // callbacks can keep returning the old image on subsequent reads.
    var earliestPixels:TimeInterval? {
        let minimum = max(planningBoundary,speechStarted ?? 0)
        return minimum > 0 ? minimum : nil
    }
    private var epoch:UInt64 = 0
    init(media:Bool = false) { self.media = media }
    var frameRate = 0
    var adaptiveFrameRate = false
    var strict = false
    private(set) var speechStarted:TimeInterval?
    func heard(at onset:TimeInterval?, now:TimeInterval = ProcessInfo.processInfo.systemUptime) {
        // Live timestamps can arrive after a newer input or an earlier
        // utterance. They can advance a lower bound, never roll it back.
        let start = onset.flatMap { $0.isFinite && $0 > 0 && $0 <= now ? $0 : nil } ?? now
        planningBoundary = max(planningBoundary,start)
        speechStarted = max(speechStarted ?? 0,planningBoundary)
    }
    private let pump = FramePump()
    // The live reader owns its stream. An executor can borrow only the
    // current raw screen pixels. It still performs its own window checks.
    var liveSource: (@MainActor (Monitor) -> ScreenReader?)?
    private func matchesStream(_ scope:ScreenScope, on display:Monitor, focus:Focus, title:Int?) -> Bool {
        guard media, let filter, filter.scope == scope, captureFocus == focus, captureTitle == title,
              !focus.isDesktop, focus.window != 0, !focus.secure, !Boundary.restricted(focus.bundle),
              title != nil || !BrowserNavigation.supports(focus.bundle) else { return false }
        return scope.permitsTransfer(to:display,protected:Self.exclusions(),
                                     age:ProcessInfo.processInfo.systemUptime - filter.time)
    }

    // A live, validated filter already describes the display and all
    // excluded processes. Consult it before asking WindowServer to
    // enumerate the same applications again. Neither reader adopts the
    // other's pump, cached OCR, or filter lifetime.
    private func borrowPixels(on display:Monitor, focus:Focus, title:Int?, after minimum:TimeInterval) async -> CGImage? {
        guard let source = liveSource?(display), source !== self, let scope = source.filter?.scope,
              source.matchesStream(scope,on:display,focus:focus,title:title) else { return nil }
        if let local = filter, local.scope.id == display.id,
           ProcessInfo.processInfo.systemUptime - local.time < ScreenScope.maximumAge,
           !scope.renews(local.scope) { return nil }
        let generation = source.epoch, owner = epoch
        let boundary = max(minimum,source.earliestPixels ?? 0)
        let size = ScreenScope.dimensions(display.bounds,scale:scope.scale)
        guard let pixels = await source.pump.borrow(after:boundary,width:size.width,height:size.height),
              epoch == owner, captureFocus == focus, captureTitle == title, !strict,
              source === liveSource?(display), generation == source.epoch,
              source.matchesStream(scope,on:display,focus:focus,title:title),
              boundary >= (earliestPixels ?? 0), boundary >= (source.earliestPixels ?? 0) else { return nil }
        return pixels
    }
    func activeBurstRate(for display: UInt32) -> Int? {
        adaptiveFrameRate && frameRate > 0 ? pump.activeBurstRate(for: display) : nil
    }
    private var captureFocus: Focus?
    private var captureTitle: Int?
    private var filter:(scope:ScreenScope,content:SCContentFilter,time:TimeInterval)?
    private struct LabelKey: Equatable {
        let monitor:Monitor
        let focus:Focus
        let bounds:CGRect?
        let title:Int?
        let signature:FrameSignature
    }
    private var reading:(key:LabelKey,task:Task<[WordBox],Error>,id:UUID)?
    private var consumers = Set<UUID>()
    private var cached:(stamp:Date,key:LabelKey,words:[WordBox])?
    private var expiry:Task<Void,Never>?
    private var labelEpoch:UInt64 = 0
    private func resetLabels() {
        labelEpoch &+= 1
        reading?.task.cancel()
        reading = nil
        consumers.removeAll()
        expiry?.cancel()
        expiry = nil
        cached = nil
    }
    private func release(_ id:UUID) {
        guard consumers.remove(id) != nil, consumers.isEmpty else { return }
        reading?.task.cancel()
        reading = nil
    }

    // This is demand-driven. No text is read merely because someone speaks.
    // The executor checks live focus and the page again after recognition.
    func labels(_ image:CGImage, monitor:Monitor, focus:Focus, bounds:CGRect?, title:Int?,
                recognize: @escaping @Sendable (CGImage) async throws -> [WordBox] = {
                    try await TextVision.readFrame($0)
                }) async throws -> [WordBox] {
        guard !focus.secure, !Boundary.restricted(focus.bundle) else { throw CancellationError() }
        let generation = labelEpoch
        let signature = await Task.detached(priority:.userInitiated) { FrameSignature(image) }.value
        try Task.checkCancellation()
        guard generation == labelEpoch else { throw CancellationError() }
        guard let signature else {
            let words = try await recognize(image)
            try Task.checkCancellation()
            guard generation == labelEpoch else { throw CancellationError() }
            return words
        }
        let key = LabelKey(monitor:monitor,focus:focus,bounds:bounds,title:title,signature:signature)
        if let cached, cached.key == key, (0..<2.5).contains(-cached.stamp.timeIntervalSinceNow) {
            LatencyTrace.record(.labelReuse,0)
            return cached.words
        }
        let consumer = UUID()
        if let pending = reading, pending.key == key {
            LatencyTrace.record(.labelReuse,outcome:.inProgress,request:pending.id)
        } else {
            reading?.task.cancel()
            consumers.removeAll()
            reading = (key,Task { try await recognize(image) },UUID())
        }
        guard let active = reading else { throw CancellationError() }
        consumers.insert(consumer)
        defer { release(consumer) }
        let words = try await withTaskCancellationHandler {
            try await active.task.value
        } onCancel: {
            Task { @MainActor [weak self] in self?.release(consumer) }
        }
        try Task.checkCancellation()
        guard reading?.id == active.id, labelEpoch == generation else { throw CancellationError() }
        cached = (Date(),key,words)
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(2500)) } catch { return }
            self?.cached = nil
        }
        return words
    }

    func clear(physicalChange:Bool = true, keepingWrite:UUID? = nil) {
        epoch &+= 1
        if physicalChange || keepingWrite == nil || editorOverlay?.version != keepingWrite {
            editorOverlay = nil
        }
        if physicalChange { invalidatePlanningFrames() }
        pump.clear()
        captureFocus = nil
        captureTitle = nil
        strict = false
        filter = nil
        if !physicalChange { resetLabels() }
    }

    private static func exclusions() -> Set<ScreenScope.Process> {
        Set(NSWorkspace.shared.runningApplications.compactMap { app -> ScreenScope.Process? in
            guard let id = app.bundleIdentifier, Boundary.restricted(id) else { return nil }
            return .init(id:app.processIdentifier,bundle:id,launched:app.launchDate)
        })
    }

    func offer(_ frame:Snapshot) -> PlanningSample? {
        guard media, let image = frame.image, let captured = pump.currentCapture(of:image),
              let filter, filter.scope.id == frame.monitor.id, filter.scope.frame == frame.monitor.bounds,
              ProcessInfo.processInfo.systemUptime - filter.time < ScreenScope.maximumAge,
              filter.scope.apps == Self.exclusions() else { return nil }
        return PlanningSample(frame:frame,captured:captured)
    }

    private func excludingSelf(_ monitor: Monitor) async throws -> SCContentFilter {
        let generation = epoch
        let now = ProcessInfo.processInfo.systemUptime
        let privateApps = Self.exclusions()
        if let cache = filter, cache.scope.id == monitor.id, cache.scope.frame == monitor.bounds,
            cache.scope.apps == privateApps
        {
            if now - cache.time < ScreenScope.maximumAge { return cache.content }
        } else {
            if filter != nil { pump.clear() }
            filter = nil
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard generation == epoch else { throw CancellationError() }
        guard privateApps == Self.exclusions() else {
            filter = nil
            pump.clear()
            throw SailError("受保护应用正在切换，已放弃这次画面。")
        }
        guard let display = content.displays.first(where: { $0.displayID == monitor.id }) else {
            throw SailError("这块屏幕已断开，请重新选择。")
        }
        let mine = content.applications.filter { $0.processID == SystemView.thisPID }
        let shielded = content.applications.filter { Boundary.restricted($0.bundleIdentifier) }
        let f: SCContentFilter
        if mine.isEmpty {
            filter = nil
            pump.clear()
            let secure = Set(shielded.map(\.processID))
            let own = content.windows.filter {
                guard let process = $0.owningApplication?.processID else { return false }
                return process == SystemView.thisPID || secure.contains(process)
            }
            f = SCContentFilter(display: display, excludingWindows: own)
        } else {
            f = SCContentFilter(display: display, excludingApplications: mine + shielded, exceptingWindows: [])
            let process = ProcessInfo.processInfo
            let scope = ScreenScope(id:monitor.id,frame:monitor.bounds,scale:f.pointPixelScale,apps:privateApps,
                                    covered:Set(shielded.map(\.processID)),constrained:process.isLowPowerModeEnabled ||
                                    process.thermalState == .serious || process.thermalState == .critical)
            if let cache = filter, scope.renews(cache.scope) {
                filter = (scope,cache.content,now)
                return cache.content
            }
            pump.clear()
            filter = (scope,f,now)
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
        need: CaptureNeed, adaptive: Bool, sameDisplays: Bool,
        initialTitle:Int? = nil, finalTitle:Int? = nil
    ) -> FrameDecision {
        guard sameDisplays, !front.secure, !after.secure, !Boundary.restricted(after.bundle),
              front.process == after.process, front.launched == after.launched, front.bundle == after.bundle
        else { return .stop }
        let changedTab = initialTitle != nil && finalTitle != nil && initialTitle != finalTitle
        let sameScene = !changedTab && front.sameWindow(as: after) && original == current
        let sameField = front.field == after.field && front.editorArea == after.editorArea
        if sameScene && sameField { return .useLatest }
        guard adaptive else { return .stop }
        // Never pair OCR from a previous editor or pixels from an old window
        // with a new one. Refresh locally without another planning request.
        if !sameScene || (need == .words && !sameField) { return .recapture }
        return .useLatest
    }

    func read(_ need: CaptureNeed, displayID: UInt32?, adaptive: Bool = false, allowDesktop: Bool = false,
              requireFresh: Bool = false, planning:(@MainActor () -> PlanningSample?)? = nil) async throws -> Snapshot {
        try await capture(need, displayID: displayID, adaptive: adaptive, allowDesktop: allowDesktop && displayID != nil,
                          requireFresh: requireFresh, retry: nil, planning:planning)
    }

    private func capture(_ need: CaptureNeed, displayID: UInt32?, adaptive: Bool, allowDesktop: Bool,
                         requireFresh: Bool, retry: Focus?, planning:(@MainActor () -> PlanningSample?)? = nil) async throws -> Snapshot {
        try Task.checkCancellation()
        let requestedAt = ProcessInfo.processInfo.systemUptime
        let epoch = self.epoch
        let checking = strict
        let selected = allowDesktop ? displayID : nil
        func verifyLifetime() throws {
            try Task.checkCancellation()
            guard epoch == self.epoch else { throw CancellationError() }
        }
        let monitors = SystemView.monitors()
        let browser: pid_t?
        if adaptive, need != .metadata, let app = SystemView.external,
           BrowserNavigation.supports(app.bundleIdentifier ?? "") {
            browser = app.processIdentifier
        } else { browser = nil }
        let front:Focus, rect:CGRect?, initialTitle:Int?, initialWrite:UUID?
        if need == .metadata {
            (front,rect) = SystemView.current(desktopOn:selected)
            initialTitle = nil
            initialWrite = nil
        } else {
            // Consume only the lease present before we yield. A new input
            // check must not accidentally be satisfied by a previous frame.
            if !requireFresh { strict = false }
            let before = try await sample(display:selected,browser:browser)
            try verifyLifetime()
            (front, rect) = (before.focus, before.bounds)
            initialWrite = before.write
            initialTitle = browser == front.process ? SystemView.browserTitleID(of:front,in:before.windows) : nil
        }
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
        let liveCheck = requireFresh || checking || retry != nil || changedPage
        let speechBoundary = speechStarted
        if changedPage { invalidatePlanningFrames() }
        let earliestFrame = earliestPixels
        if let planning, initialWrite == nil, adaptive, !media, !liveCheck, !strict, need == .image, displayID == monitor.id,
           let candidate = planning(),
           candidate.matches(boundary:earliestFrame ?? 0,started:requestedAt,
                             now:ProcessInfo.processInfo.systemUptime,display:monitor,screens:monitors,
                             focus:front,bounds:rect,title:initialTitle,mouse:pointer),
           monitors == SystemView.monitors() {
            speechStarted = nil
            return candidate.frame
        }
        var shared: CGImage?
        if !media, adaptive, frameRate > 0, !checking, retry == nil, need == .image,
           monitor.id == displayID, allowDesktop, !changedPage {
            shared = await borrowPixels(on:monitor,focus:front,title:initialTitle,
                                        after:max(earliestFrame ?? 0,liveCheck ? requestedAt : 0))
            try verifyLifetime()
        }
        let filterForCapture:SCContentFilter?
        if shared == nil {
            filterForCapture = try await excludingSelf(monitor)
            try verifyLifetime()
        } else { filterForCapture = nil }
        let shot: CGImage
        do {
            if let shared {
                shot = shared
            } else if let f = filterForCapture {
                let size = ScreenScope.dimensions(monitor.bounds,scale:f.pointPixelScale)
                let config = SCStreamConfiguration()
                config.width = size.width
                config.height = size.height
                config.showsCursor = false
                config.capturesAudio = false
                config.scalesToFit = true
                if frameRate > 0 {
                    let warm = adaptive && adaptiveFrameRate && allowDesktop && displayID == monitor.id
                        && filter?.scope.constrained == false
                    shot = try await pump.read(f, config:config, fps:frameRate, verify:liveCheck, after:earliestPixels,
                                               adaptiveDisplay: adaptiveFrameRate ? monitor.id : nil,keepWarm:warm)
                } else {
                    shot = try await SCScreenshotManager.captureImage(contentFilter: f, configuration: config)
                }
            } else { throw CancellationError() }
            try verifyLifetime()
            if speechBoundary == speechStarted { speechStarted = nil }
        } catch is CancellationError { throw CancellationError() } catch {
            try verifyLifetime()
            pump.clear()
            filter = nil
            throw SailError("没有取得屏幕画面。请检查录屏权限和显示器连接。")
        }
        guard let sample = await Task.detached(priority: .userInitiated, operation: { Luma(image: shot) }).value else {
            throw SailError("读取屏幕像素失败。")
        }
        try verifyLifetime()
        var words = [WordBox]()
        if need == .words {
            words = try await labels(shot,monitor:monitor,focus:front,bounds:rect,title:initialTitle)
            try verifyLifetime()
        }
        try Task.checkCancellation()
        let sampled = try await self.sample(display:selected,browser:browser)
        try verifyLifetime()
        let (after,newRect,windows,finalWrite) = sampled
        let sameDisplays = monitors == SystemView.monitors()
        let finalTitle = initialTitle != nil && front.sameWindow(as:after) && sameDisplays
            ? SystemView.browserTitleID(of:after,in:windows) : nil
        let resultState = Self.reconcile(front, after, original: rect, current: newRect, need: need,
                                         adaptive: adaptive, sameDisplays: sameDisplays,
                                         initialTitle:initialTitle,finalTitle:finalTitle)
        switch resultState {
        case .useLatest: break
        case .recapture where retry == nil:
            return try await capture(need, displayID: monitor.id, adaptive: adaptive, allowDesktop: allowDesktop,
                                     requireFresh: requireFresh, retry: after)
        case .recapture, .stop:
            clear()
            if !sameDisplays { throw SailError("显示器布局已改变，请重新选择共享屏幕。") }
            if after.secure || Boundary.restricted(after.bundle) { throw SailError("当前窗口受保护，已停止读取。") }
            if !front.sameWindow(as: after) || rect != newRect { throw SailError("前台窗口已切换，已放弃旧画面。") }
            if initialTitle != finalTitle { throw SailError("浏览器页面仍在切换，已放弃旧画面。") }
            throw SailError("输入框仍在切换，未向新位置输入。")
        }
        var result = Snapshot(
            monitor: monitor, monitors: monitors, focus: after, image: shot, sample: sample, words: words,
            mouse: pointer, windowBounds: rect)
        if adaptive { result.otherWindow = SystemView.sibling(of: after, in: windows, on: monitor)?.id }
        if let initialTitle, initialTitle == finalTitle {
            result.browserTitleID = initialTitle
            if initialWrite == finalWrite, initialWrite == editorOverlay?.version {
                result.editorWrite = finalWrite
            }
        }
        return result
    }
}
