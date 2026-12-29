import AppKit
import SailCore
import WebKit

/// Common handshake and visible sharing indicator. Native operator calls
/// never construct a web view. Compatibility and voice playback use an
/// isolated page without URLs, credentials or device access.
@MainActor final class MediaPeer: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private var view: WKWebView?
    private var indicator: NSPanel?
    private weak var indicatorText: NSTextField?
    private var loaded = false
    private var pageLoad: AsyncStream<Void>.Continuation?
    private var ended = false
    private var wantsVideo = false
    private(set) var partialOffer = false
    private var handshake: MediaHandshake?
    private var callID: UUID?
    private(set) var path: CallTransport = .system
    private var exhausted = false
    private(set) var captureState = LiveCaptureState.connecting
    private(set) var transport = CaptureTransport()
    private var changes: AsyncStream<Void>.Continuation?
    private(set) var connectionTimes = [LatencyStage: Int]()
    private var operations = [UUID: CheckedContinuation<Any?, Error>]()
    var event: ((Data) -> Void)?
    var failed: ((String) -> Void)?

    #if VOX_RTC && canImport(VoxRTC)
    private(set) var native: NativeRTC?
    private var reader: Task<Void,Never>?
    private var accepted = false

    private func receiveNative(_ signal: RTCSignal) {
        guard !ended else { return }
        defer { changes?.yield(()) }
        switch signal {
        case .route: receiveLink(.route)
        case .secure: receiveLink(.secure)
        case .channel: receiveLink(.open)
        case .accepted: accepted = true
        case .message(let data): event?(data)
        case .noRoute:
            exhausted = true
            transport.disconnect()
            native?.stop()
            if handshake == nil { failed?(path.routeFailure) }
        case .offer, .disconnected, .rejected:
            transport.disconnect()
            native?.stop()
            if case .rejected = signal { failed?("实时服务未接受共享所需的媒体通道，麦克风未启动。") }
            else { failed?("原生通话通道已断开。") }
        }
    }
    #endif

    /// Load only the bundled, isolated page while the app reads its keychain.
    /// No peer, media tracks or network offer are created until engine.open.
    func prepareSystemPage() {
        guard view == nil, !ended else { return }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = false
        cfg.preferences.inactiveSchedulingPolicy = .none
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.userContentController.add(self, name: "sailMedia")
        let page = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 180), configuration: cfg)
        view = page
        page.navigationDelegate = self
        page.loadHTMLString(Self.document, baseURL: URL(string: "https://localhost/"))
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === view, !ended else { return }
        loaded = true
        pageLoad?.finish()
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if !loaded { discardPage(webView) }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if !loaded { discardPage(webView) }
    }
    private func discardPage(_ webView: WKWebView) {
        guard webView === view else { return }
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "sailMedia")
        webView.navigationDelegate = nil
        view = nil
        loaded = false
        pageLoad?.finish()
    }
    private func waitForPage() async throws {
        try Task.checkCancellation()
        guard !ended else { throw CancellationError() }
        if loaded { return }
        guard pageLoad == nil else { throw SailError("正在启动本地 WebRTC 组件。") }
        // Register on the main actor before suspending. Closing or losing the
        // page wakes the same waiter, even if no navigation callback follows.
        let (events, completion) = AsyncStream<Void>.makeStream()
        pageLoad = completion
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(7)) } catch { return }
            completion.finish()
        }
        defer {
            timeout.cancel()
            pageLoad = nil
        }
        var iterator = events.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
        guard !ended else { throw CancellationError() }
        guard loaded else { throw SailError("无法启动本地 WebRTC 组件。") }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === view else { return }
        if !loaded || (failed == nil && indicator == nil && operations.isEmpty && !ended) {
            // A preloaded page may be evicted while the Keychain is locked.
            // Let offer() build a fresh one without retrying a remote session.
            discardPage(webView)
            return
        }
        if !ended {
            transport.disconnect()
            failed?("视频组件意外关闭。")
            changes?.yield(())
        }
    }
    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let address = navigationAction.request.url?.absoluteString ?? ""
        decisionHandler(!loaded && ["https://localhost/", "about:blank"].contains(address) ? .allow : .cancel)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !ended, message.webView === view, message.frameInfo.isMainFrame,
              message.name == "sailMedia" else { return }
        // Only the local WebKit bridge posts dictionaries. Remote wire events
        // always arrive as strings and still go through the session decoder.
        if let progress = message.body as? [String: String] {
            if let raw = progress["link"], let event = LinkEvent(rawValue: raw) { receiveLink(event) }
            // Readiness can arrive out of phase order, including after the
            // first service message. Wake the waiter even for a late flag.
            changes?.yield(())
            return
        }
        guard let signal = message.body as? String, signal.utf8.count < 180_000 else { return }
        defer { changes?.yield(()) }
        if signal == "closed" {
            transport.disconnect()
            failed?("实时通话已断开。")
            return
        }
        event?(Data(signal.utf8))
    }
    /// WebKit starts the real-time audio clock only in a visible window. Keep a
    /// small, non-activating indicator on screen throughout the session.
    private func attachIndicator(test: Bool) {
        guard let screen = NSScreen.main, indicator == nil else { return }
        let rect = screen.visibleFrame
        let frame = NSRect(x: rect.minX + 14, y: rect.maxY - 49, width: 196, height: 34)
        let bar = NSPanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        bar.isReleasedWhenClosed = false
        bar.hidesOnDeactivate = false
        bar.ignoresMouseEvents = true
        bar.level = .statusBar
        bar.isOpaque = false
        bar.backgroundColor = .clear
        bar.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let row = NSView(frame: NSRect(origin: .zero, size: frame.size))
        row.wantsLayer = true
        row.layer?.backgroundColor = NSColor(calibratedWhite: 0.1, alpha: 0.94).cgColor
        row.layer?.cornerRadius = 15
        row.layer?.masksToBounds = true
        let light = view ?? NSView(frame:.zero)
        light.frame = NSRect(x: 14, y: 12, width: 10, height: 10)
        light.wantsLayer = true
        light.layer?.cornerRadius = 5
        light.layer?.masksToBounds = true
        if view == nil { light.layer?.backgroundColor = NSColor.systemTeal.cgColor }
        row.addSubview(light)
        let label = NSTextField(labelWithString: test ? "声帆 · 合成媒体自检" : "声帆 · 连接中，尚未收音")
        if !test { indicatorText = label }
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.frame = NSRect(x: 32, y: 7, width: 157, height: 20)
        row.addSubview(label)
        bar.contentView = row
        bar.orderFrontRegardless()
        indicator = bar
    }
    func microphone(active: Bool) {
        captureState.microphone(active:active)
        switch captureState {
        case .recording: indicatorText?.stringValue = wantsVideo ? "声帆 · 屏幕和麦克风" : "声帆 · 仅共享麦克风"
        case .ready: indicatorText?.stringValue = "声帆 · 正在恢复麦克风"
        default: break
        }
    }
    func offer(testOnly: Bool, withVideo: Bool = true, operating: Bool = false, omni: Bool = false,
               preferred: CallTransport = .system, request: UUID? = nil) async throws
        -> String
    {
        try Task.checkCancellation()
        guard !ended else { throw CancellationError() }
        wantsVideo = withVideo
        #if VOX_RTC && canImport(VoxRTC)
        if preferred.selected(operating: operating, video: withVideo, omni: omni) == .native {
            // Probe codecs without creating an input device. A compatibility
            // fallback is allowed only before the first authenticated request.
            do {
                _ = try SpeechOpus()
                let link = try NativeRTC()
                native = link
                let local = try await link.offer()
                try Task.checkCancellation()
                guard native === link, !ended else { throw CancellationError() }
                guard let sdp = Self.localDescription(local.sdp) else { throw SailError("无法生成本地连接参数。") }
                try Self.requireTracks(in: sdp, video: true)
                partialOffer = local.partial
                path = .native
                reader = Task { [weak self, weak link, events=link.events] in
                    for await signal in events {
                        guard let self, let link, self.native === link, !Task.isCancelled else { return }
                        self.receiveNative(signal)
                        if case .noRoute = signal { return }
                        if case .rejected = signal { return }
                        if case .disconnected = signal { return }
                    }
                    if let self, let link, self.native === link, !Task.isCancelled {
                        self.receiveNative(.disconnected)
                    }
                }
                attachIndicator(test:testOnly)
                return sdp
            } catch {
                native?.stop()
                native = nil
                if ended || Task.isCancelled || error is CancellationError { throw CancellationError() }
                if testOnly { throw error }
                LatencyTrace.record(.mediaPath,outcome:.failed,request:request,kind:.native)
            }
        }
        #endif
        prepareSystemPage()
        attachIndicator(test: testOnly)
        // WebKit doesn't cancel a pending JavaScript promise with the Swift
        // task. This peer belongs to a single offer, so close it on cancellation
        // to release both the waiting continuation and the sharing indicator.
        let value = try await withTaskCancellationHandler {
            try await waitForPage()
            return try await run(
                "return await engine.open(dry,withVideo,operating,omni)",
                ["dry": testOnly, "withVideo": withVideo, "operating": operating, "omni": omni])
        } onCancel: {
            Task { @MainActor [weak self] in self?.close() }
        }
        guard let offer = value as? [String: Any], let sdp = Self.localDescription(offer["sdp"] as? String)
        else { throw SailError("WebRTC 未生成有效的本地连接参数。") }
        partialOffer = offer["partial"] as? Bool == true
        try Self.requireTracks(in: sdp, video: withVideo)
        return sdp
    }
    private static func localDescription(_ value: String?) -> String? {
        guard let sdp = value, sdp.hasPrefix("v=0"), sdp.contains("a=ice-ufrag:"),
              sdp.contains("a=ice-pwd:"), sdp.contains("a=fingerprint:") else { return nil }
        return sdp
    }
    private static func requireTracks(in sdp: String, video withVideo: Bool) throws {
        guard sdp.localizedCaseInsensitiveContains("m=video ") == withVideo else { throw SailError("视频通道与授权范围不一致。") }
        for token in ["m=audio ", "m=application ", "opus/48000"] + (withVideo ? ["H264/90000"] : [])
        where !sdp.localizedCaseInsensitiveContains(token) {
            throw SailError("本机媒体组件未提供通话所需的音频、视频或数据通道。")
        }
    }
    func connect(_ sdp: String) async throws {
        #if VOX_RTC && canImport(VoxRTC)
        if let native { return try native.answer(sdp) }
        #endif
        _ = try await run("await engine.answer(description)", ["description": sdp])
    }
    private func record(_ current: MediaHandshake, _ outcome: LatencyOutcome) {
        let stage = current.phase.stage
        let elapsed = LatencyTrace.ms(since: current.since)
        connectionTimes[stage] = elapsed
        if let callID { LatencyTrace.record(stage, elapsed, outcome: outcome, request: callID, kind: path.kind) }
    }
    private enum LinkEvent: String { case route, secure, open }

    /// Both adapters may report an open channel before the secure connection.
    /// Record the actual flag even if the phase clock has already moved on.
    private func receiveLink(_ event: LinkEvent) {
        let phase: MediaHandshake.Phase
        switch event {
        case .route: phase = .encryption
        case .secure: transport.connected(); phase = .channel
        case .open: transport.opened(); phase = .session
        }
        guard let current = handshake, handshake?.advance(to: phase) == true else { return }
        record(current, .ok)
        changes?.yield(())
    }

    /// Install the observer before applying the answer. A fast start packet
    /// may arrive before setRemoteDescription's completion reaches Swift.
    func establish(_ sdp: String, callID: UUID? = nil, confirmed: () throws -> Bool) async throws {
        guard !ended, changes == nil else { throw CancellationError() }
        let (updates, notify) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        changes = notify
        self.callID = callID
        handshake = MediaHandshake()
        defer {
            notify.finish()
            changes = nil
            handshake = nil
            self.callID = nil
        }
        do {
            try await connect(sdp)
            var iterator = updates.makeAsyncIterator()
            while let current = handshake, !ended {
                try Task.checkCancellation()
                if exhausted { throw SailError(path.routeFailure) }
                let session = try confirmed()
                var negotiated = session
                #if VOX_RTC && canImport(VoxRTC)
                if native != nil { negotiated = session && accepted }
                #endif
                if transport.permitsCapture(session:negotiated) {
                    #if VOX_RTC && canImport(VoxRTC)
                    try native?.confirm()
                    #endif
                    if let callID { LatencyTrace.record(.mediaPath, request:callID, kind:path.kind) }
                    record(current, .ok)
                    captureState.confirm(callID)
                    return
                }
                let until = current.deadline
                guard ContinuousClock.now < until else { throw MediaHandshake.Expired(phase: current.phase, route: path) }
                let timer = Task {
                    do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
                    notify.yield(())
                }
                let awakened: Void? = await iterator.next()
                timer.cancel()
                if awakened == nil { break }
            }
            throw CancellationError()
        } catch {
            if let current = handshake {
                record(current, error is CancellationError ? .cancelled :
                       (exhausted ? .network : error is MediaHandshake.Expired ? .timeout : .failed))
            }
            throw error
        }
    }
    fileprivate func syntheticAnswer() async throws {
        guard let answer = try await run("return await engine.syntheticAnswer()", [:]) as? String else {
            throw SailError("合成应答未生成。")
        }
        try await connect(answer)
    }
    fileprivate func outgoing() async throws -> (Int, Int) {
        #if VOX_RTC && canImport(VoxRTC)
        if let native { return native.sent }
        #endif
        let stats = try await run("return await engine.stats()", [:]) as? [String: Any]
        return (stats?["audio"] as? Int ?? 0, stats?["video"] as? Int ?? 0)
    }
    /// Return the audio clock's actual queued duration, including this
    /// packet. A slow bridge must not introduce another fixed polling delay.
    @discardableResult
    func audio(_ pcm: Data, rate: Int = 24000, backlog: TimeInterval = 0) async throws -> Int {
        let speed = LiveMediaPace.playbackRate(age:backlog)
        let result = try await run("return engine.play(bytes,rate,speed)",
            ["bytes":pcm.base64EncodedString(), "rate":rate, "speed":speed])
        guard let depth = result as? Int, (0...1400).contains(depth) else { throw SailError("通话音频时钟不可用。") }
        return depth
    }
    var videoDemand: LiveFilm.Demand {
        #if VOX_RTC && canImport(VoxRTC)
        if let native { return native.videoDemand }
        #endif
        return .normal
    }
    private(set) var videoLimited = false
    func frame(_ jpeg: Data, refresh:Bool = false) async throws {
        guard wantsVideo else { throw SailError("仅语音模式禁止传入图像。") }
        #if VOX_RTC && canImport(VoxRTC)
        if let native { return try await native.sendFrame(jpeg,refresh:refresh) }
        #endif
        let hint = try await run("return await engine.show(picture,refresh)",
                                 ["picture": jpeg.base64EncodedString(),"refresh":refresh])
        videoLimited = hint as? Bool ?? false
    }
    func write(_ data: String) async throws {
        #if VOX_RTC && canImport(VoxRTC)
        if let native { return try native.send(data) }
        #endif
        _ = try await run("engine.send(packet)", ["packet": data])
    }
    private func run(_ code: String, _ values: [String: Any]) async throws -> Any? {
        try Task.checkCancellation()
        guard let view, !ended else { throw CancellationError() }
        do {
            let id = UUID()
            let timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(code.contains("engine.open") ? 14 : 5)) } catch { return }
                let stage = code.contains("engine.open") ? "初始化" : code.contains("engine.show") ? "传入画面" : "处理媒体数据"
                self?.operations.removeValue(forKey: id)?.resume(throwing: SailError("实时通话" + stage + "超时。"))
            }
            defer { timeout.cancel() }
            let result: Any? = try await withCheckedThrowingContinuation { reply in
                operations[id] = reply
                // Promise rejections are frequently returned without WKJavaScriptExceptionMessage.
                // Only pass fixed error tags across the bridge, never SDP or page exception text.
                let guarded = """
                    try { \(code); } catch (e) {
                        const known = ["AUDIO_CLOCK","NO_MEDIA","NO_VIDEO","AUDIO_DELAY","NO_OFFER","CLOSED"];
                        return {mediaFailure: known.includes(e?.message) ? e.message : "FAILED"};
                    }
                    """
                view.callAsyncJavaScript(guarded, arguments: values, in: nil, in: .page) { [weak self] value in
                    guard let reply = self?.operations.removeValue(forKey: id) else { return }
                    switch value {
                    case .success(let x): reply.resume(returning: x)
                    case .failure(let error): reply.resume(throwing: error)
                    }
                }
            }
            try Task.checkCancellation()
            guard !ended else { throw CancellationError() }
            if let marker = (result as? [String: Any])?["mediaFailure"] as? String {
                throw Self.failure(code, marker)
            }
            return result
        } catch {
            try Task.checkCancellation()
            if ended { throw CancellationError() }
            if let known = error as? SailError { throw known }
            throw Self.failure(code, "WEBKIT")
        }
    }
    private static func failure(_ operation: String, _ marker: String) -> SailError {
        switch marker {
        case "AUDIO_CLOCK": return SailError("实时音频时钟未启动，请检查声音输出设备。")
        case "NO_MEDIA": return SailError("当前 WebKit 不支持完整的 WebRTC 媒体通道。")
        case "NO_VIDEO": return SailError("对方未接受视频轨道，已停止连接。")
        case "NO_AUDIO": return SailError("实时服务未接通音频上行，麦克风未启动。")
        case "AUDIO_DELAY": return SailError("WebRTC 音频排队超过 1.2 秒。")
        case "NO_OFFER": return SailError("WebRTC 尚未生成本地网络连接参数。")
        case "CLOSED": return SailError("实时数据通道已断开。")
        default:
            let stage =
                operation.contains("engine.open")
                ? "生成连接请求"
                : operation.contains("engine.answer")
                    ? "应用服务端应答"
                    : operation.contains("engine.play") ? "发送音频" : operation.contains("engine.show") ? "传入画面" : "处理通话数据"
            return SailError("WebRTC 在「" + stage + "」时失败。")
        }
    }
    func close() {
        guard !ended else { return }
        ended = true
        transport.disconnect()
        captureState = .closed
        pageLoad?.finish()
        changes?.finish()
        indicator?.orderOut(nil)
        indicator?.contentView = nil
        indicator?.close()
        indicator = nil
        event = nil
        failed = nil
        #if VOX_RTC && canImport(VoxRTC)
        reader?.cancel()
        reader = nil
        native?.stop()
        native = nil
        #endif
        guard let view else { return }
        let pending = operations.values
        operations.removeAll()
        for reply in pending { reply.resume(throwing: CancellationError()) }
        view.configuration.userContentController.removeScriptMessageHandler(forName: "sailMedia")
        view.navigationDelegate = nil
        view.stopLoading()
        view.evaluateJavaScript("engine.finish()") { [view] _, _ in _ = view }
        self.view = nil
    }
    private static let document = #"""
        <!doctype html><html lang="zh"><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; media-src blob:; base-uri 'none'; form-action 'none'">
        <title>声帆媒体通道</title><style>html,body{background:#ff6969;margin:0}</style></head><body>
        <script>
        'use strict';
        const engine = (() => {
            let rtc, port, mixing, destination, screen, brush, stream, uplink, video, cursor = 0, stopped = false;
            let monitorVideo = false;
            const maxSide = \#(LiveFilm.maximumSide);
            const options = {iceServers:[],bundlePolicy:"max-bundle"};
            const sendToHost = payload => {
                if (!stopped) window.webkit.messageHandlers.sailMedia.postMessage(payload);
            };
            function reportReady() {
                if (rtc.connectionState === "connected") sendToHost({link:"secure"});
                if (port?.readyState === "open") sendToHost({link:"open"});
            }
            async function open(dry,withVideo,operating,omni) {
                if (dry) document.documentElement.style.background = "#3dd7b2";
                if (typeof RTCPeerConnection !== 'function' || typeof AudioContext !== 'function' ||
                    (withVideo && !HTMLCanvasElement.prototype.captureStream)) throw Error("NO_MEDIA");
                let track;
                if (withVideo) {
                monitorVideo = operating;
                screen = document.createElement("canvas");
                screen.width = maxSide;
                screen.height = 648;
                brush = screen.getContext("2d",{alpha:false});
                brush.fillStyle = "#101822";
                brush.fillRect(0,0,screen.width,screen.height);
                stream = screen.captureStream(operating ? \#(LiveFilm.peakFPS) : 2);
                track = stream.getVideoTracks()[0];
                if (!track) throw Error("NO_MEDIA");
                }
                rtc = new RTCPeerConnection(options);
                mixing = new AudioContext();
                destination = mixing.createMediaStreamDestination();
                const before = mixing.currentTime;
                await Promise.race([
                    mixing.resume(),
                    new Promise((_,reject) => setTimeout(() => reject(Error("AUDIO_CLOCK")),3200))
                ]);
                const clockDeadline = performance.now() + 160;
                const audio = destination.stream.getAudioTracks()[0];
                // Operator feedback stays in the compact caption panel. Only
                // conversation-only calls play the incoming audio track.
                if (!operating) {
                    rtc.ontrack = e => {
                        if (e.track.kind === "audio" && !stopped)
                            mixing.createMediaStreamSource(new MediaStream([e.track])).connect(mixing.destination);
                    };
                }
                uplink = rtc.addTransceiver(audio,{direction:"sendrecv",streams:[destination.stream]});
                if (withVideo) video = rtc.addTransceiver(track,{direction:"sendonly",streams:[stream]});
                if (video?.setCodecPreferences && RTCRtpSender.getCapabilities) {
                    const codecs = RTCRtpSender.getCapabilities("video")?.codecs ?? [];
                    const h264 = codecs.filter(c => c.mimeType.toLowerCase() === "video/h264");
                    if (h264.length) video.setCodecPreferences(h264);
                }
                function progress() {
                    if (stopped) return;
                    if (["connected","completed"].includes(rtc.iceConnectionState)) sendToHost({link:"route"});
                    reportReady();
                }
                const closed = () => sendToHost("closed");
                function stateChanged(state) {
                    if (["failed","disconnected","closed"].includes(state)) closed();
                    else progress();
                }
                function receive(data,remote) {
                    if (typeof data !== "string" || data.length >= 180000) return;
                    if (remote && port !== remote) { port = remote; progress(); }
                    sendToHost(data);
                }
                port = rtc.createDataChannel("oai-events",{ordered:true});
                port.onopen = progress;
                port.onmessage = e => receive(e.data);
                if (omni) rtc.ondatachannel = e => {
                    const remote = e.channel;
                    remote.onopen = () => sendToHost({link:"open"});
                    if (remote.readyState === "open") sendToHost({link:"open"});
                    remote.onmessage = message => receive(message.data,remote);
                    remote.onclose = closed;
                };
                port.onclose = closed;
                rtc.oniceconnectionstatechange = () => stateChanged(rtc.iceConnectionState);
                rtc.onconnectionstatechange = () => stateChanged(rtc.connectionState);
                const offer = await rtc.createOffer();
                // Build the local description while the clock starts. A resumed
                // context alone is insufficient: require an actual audio tick.
                while (!stopped && mixing.currentTime <= before && performance.now() < clockDeadline) {
                    await new Promise(resolve => setTimeout(resolve,8));
                }
                if (stopped) throw Error("CLOSED");
                if (mixing.currentTime <= before) throw Error("AUDIO_CLOCK");
                await rtc.setLocalDescription(offer);
                // WebKit may never report complete after a failed mDNS registration.
                // Local ICE remains active and can initiate checks against the answer.
                if (rtc.iceGatheringState !== "complete") {
                    await new Promise(resolve => {
                        function done() {
                            clearTimeout(maximum);
                            rtc.removeEventListener("icegatheringstatechange",ready);
                            resolve();
                        }
                        function ready() { if (rtc.iceGatheringState === "complete") done(); }
                        const maximum = setTimeout(done, 1500);
                        rtc.addEventListener("icegatheringstatechange",ready);
                        ready();
                    });
                }
                if (stopped) throw Error("CLOSED");
                const sdp = rtc.localDescription?.sdp;
                if (!sdp || rtc.signalingState !== "have-local-offer") throw Error("NO_OFFER");
                return {sdp, partial:rtc.iceGatheringState !== "complete"};
            }
            async function syntheticAnswer() {
                const other = new RTCPeerConnection(options);
                try {
                    await other.setRemoteDescription(rtc.localDescription);
                    return (await other.createAnswer()).sdp;
                } finally { other.close(); }
            }
            async function stats() {
                const counts = {audio:0,video:0};
                (await rtc.getStats()).forEach(row => {
                    if (row.type !== "outbound-rtp") return;
                    const kind = row.kind || row.mediaType;
                    if (kind === "audio" || kind === "video") counts[kind] += row.packetsSent || 0;
                });
                return counts;
            }
            async function answer(sdp) {
                await rtc.setRemoteDescription({type:"answer",sdp});
                if (!["sendonly","sendrecv"].includes(uplink?.currentDirection) ||
                    uplink.sender.track?.readyState !== "live") throw Error("NO_AUDIO");
                if (video && video.currentDirection !== "sendonly") throw Error("NO_VIDEO");
                reportReady();
            }
            // Ask WebKit only for this sender's transport health. Never
            // await a stats call on the capture path or overlap probes.
            let probing = false, pollAfter = 0, limitedUntil = 0;
            function videoLimited() {
                const now = performance.now();
                if (!probing && now >= pollAfter && typeof video.sender?.getStats === "function") {
                    probing = true;
                    pollAfter = now + 800;
                    Promise.resolve().then(() => video.sender.getStats()).then(stats => {
                        stats.forEach(row => {
                            if (row.type === "outbound-rtp" &&
                                ["bandwidth","cpu"].includes(row.qualityLimitationReason))
                                limitedUntil = performance.now() + 1200;
                        });
                    }).catch(() => {}).finally(() => { probing = false; });
                }
                return now < limitedUntil;
            }
            async function show(picture,refresh) {
                if (!video || !screen) throw Error("NO_VIDEO");
                const bitmap = new Image();
                bitmap.src = "data:image/jpeg;base64,"+picture;
                await bitmap.decode();
                if (stopped) return;
                const scale = Math.min(1,maxSide/bitmap.width,maxSide/bitmap.height);
                const aligned = size => Math.max(2,Math.round(size * scale / 2)*2);
                const w = aligned(bitmap.width), h = aligned(bitmap.height);
                if (screen.width !== w || screen.height !== h) { screen.width = w; screen.height = h; }
                brush.drawImage(bitmap,0,0,w,h);
                // WebKit owns the H.264 encoder. Request an immediate
                // canvas frame where supported; do not reset the track.
                if (refresh) stream?.getVideoTracks()[0]?.requestFrame?.();
                return monitorVideo && videoLimited();
            }
            function play(data,rate,speed) {
                if (stopped) return;
                const raw = atob(data);
                const length = raw.length/2;
                const packet = mixing.createBuffer(1,length,rate);
                const mono = packet.getChannelData(0);
                for (let i=0; i<length; ++i) {
                    let n = raw.charCodeAt(2*i) | (raw.charCodeAt(2*i+1)<<8);
                    mono[i] = (n < 32768 ? n : n-65536)/32768;
                }
                const source = mixing.createBufferSource();
                source.buffer = packet;
                source.connect(destination);
                const now = mixing.currentTime;
                if (cursor > now + 1.2) throw Error("AUDIO_DELAY");
                cursor = Math.max(cursor,now+0.012);
                // Every queued buffer plays in order. The sender adjusts
                // duration only while recovering from a capture backlog.
                source.playbackRate.value = speed;
                source.start(cursor);
                cursor += packet.duration / speed;
                return Math.round((cursor-now)*1000);
            }
            function send(message) {
                if (port?.readyState === "open") port.send(message);
            }
            function finish() {
                if (stopped) return;
                stopped = true;
                send(JSON.stringify({type:"session.close"}));
                for (const t of stream?.getTracks() ?? []) t.stop();
                for (const t of destination?.stream.getTracks() ?? []) t.stop();
                if (mixing) mixing.close().catch(()=>{});
                port?.close();
                rtc?.close();
            }
            return {open,answer,play,show,send,finish,syntheticAnswer,stats};
        })();
        </script></body></html>
        """#
}

@MainActor public enum MediaCheck {
    /// Build both descriptions in WebKit using synthetic tracks and no external server.
    public static func run(jpeg: Data) async throws {
        let media = MediaPeer()
        defer { media.close() }
        _ = try await media.offer(testOnly: true)
        try await media.syntheticAnswer()
        try await media.audio(Data(repeating: 0, count: 4800))
        try await media.frame(jpeg)
        media.close()
        let operating = MediaPeer()
        defer { operating.close() }
        let started = ContinuousClock.now
        operating.prepareSystemPage()
        let operatorOffer = try await operating.offer(testOnly: true, operating: true)
        print("✓ 本机 WebRTC 操作通道生成连接请求耗时 \(LatencyTrace.ms(since: started)) ms")
        guard operating.path == .system, operatorOffer.contains("m=video "), operatorOffer.contains("m=application ") else {
            throw SailError("实时操作缺少视频或事件通道。")
        }
        try await operating.syntheticAnswer()
        // Deliver 600 ms after a simulated window switch. The old path
        // rejected the combined PCM before it reached WebKit.
        let silence = MonoConverter.Block(data: Data(repeating: 0, count: 4800), rms: 0, time: 0)
        let burst = try LiveAudioPackets.split(Array(repeating: silence, count: 6))
        var pace = LiveMediaPace()
        var maximum = 0
        for packet in burst {
            let pause = pace.delay(at:ProcessInfo.processInfo.systemUptime)
            if pause > .zero { try await Task.sleep(for:pause) }
            let depth = try await operating.audio(packet,backlog:0.6)
            guard depth > 0 else { throw SailError("没有收到实时音频缓冲时长。") }
            pace.queued(milliseconds:depth,now:ProcessInfo.processInfo.systemUptime)
            maximum = max(maximum,depth)
        }
        print("✓ 音频时钟返回有效，模拟补发时媒体缓冲峰值 \(maximum) ms")
        try await operating.frame(jpeg)
        try await operating.audio(silence.data)
        print("✓ 600 ms 静音积压分包补发，后续图像与音频已提交给 WebKit")
        operating.close()
        let omni = MediaPeer()
        defer { omni.close() }
        _ = try await omni.offer(testOnly: true, operating: true, omni: true, preferred: .native)
        guard omni.path == .system else { throw SailError("Omni 媒体通道选择错误。") }
        try await omni.syntheticAnswer()
        try await omni.audio(silence.data)
        try await omni.frame(jpeg)
        omni.close()
        print("✓ Live 默认系统通道与 Omni 系统通道均已验证")
        let onlyVoice = MediaPeer()
        defer { onlyVoice.close() }
        let offer = try await onlyVoice.offer(testOnly: true, withVideo: false)
        guard !offer.contains("m=video ") else { throw SailError("发现意外的视频通道。") }
        try await onlyVoice.syntheticAnswer()
        try await onlyVoice.audio(Data(repeating: 0, count: 4800))
        var refused = false
        do { try await onlyVoice.frame(jpeg) } catch { refused = true }
        guard refused else { throw SailError("语音模式未拦截图像。") }
    }

    /// A single explicitly authorized OpenAI session. No capture, speech recognition,
    /// command execution, external page, user-supplied destination or automatic retry.
    public static func checkOpenAI(jpeg: Data, key: String) async throws -> String {
        let media = MediaPeer()
        defer { media.close() }
        var failure: SailError?
        var listener: LiveOperator?
        media.failed = { failure = SailError($0) }
        media.event = { data in
            do {
                if try listener?.consume(data) == .stop { failure = SailError("服务端提前结束通话。") }
            } catch { failure = SailError("实时服务没有接受测试会话。") }
        }
        let offer = try await media.offer(testOnly: true, operating: true)
        let agreement = try await LiveSession.start(offer: offer, key: key, wake: "声帆", operating: true)
        listener = LiveOperator(id: agreement.id, currentProtocol:true)
        let start = ContinuousClock.now
        try await media.establish(agreement.answer) {
            if let failure { throw failure }
            return listener?.ready == true
        }
        let connected = LatencyTrace.ms(since: start)
        let stages: [LatencyStage] = [.rtcRoute,.rtcHandshake,.rtcEvents,.rtcSession]
        let detail = stages.compactMap { stage in
            media.connectionTimes[stage].map { "\(stage.rawValue) \($0) ms" }
        }.joined(separator: " · ")
        let testing = ContinuousClock.now
        let silence = Data(repeating: 0, count: 4800)
        #if VOX_RTC && canImport(VoxRTC)
        let opus = try media.native.map { _ in try SpeechOpus() }
        let lease = try media.native?.beginAudio()
        #endif
        for i in 0..<18 {
            if let failure { throw failure }
            if testing.duration(to: .now) >= .seconds(4) { break }
            #if VOX_RTC && canImport(VoxRTC)
            if let link = media.native, let opus, let lease {
                for _ in 0..<5 { _ = try link.submit(opus.compress(Data(silence.prefix(SpeechOpus.bytes))),epoch:lease) }
            } else { try await media.audio(silence) }
            #else
            try await media.audio(silence)
            #endif
            if i % 3 == 0 { try await media.frame(jpeg) }
            try await Task.sleep(for: .milliseconds(100))
            if i >= 5 && i % 3 == 2 {
                let (audio, video) = try await media.outgoing()
                if audio > 0 && video > 0 {
                    return "已收到 session.started，用时 \(connected) ms（\(detail)）。静音包 \(audio)，合成视频包 \(video)，ICE 限时继续 \(media.partialOffer)。"
                }
            }
        }
        throw SailError("OpenAI 会话已建立，但没有确认两路媒体都在发送。")
    }
}
