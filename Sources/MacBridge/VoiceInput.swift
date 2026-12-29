import AVFoundation
import Combine
import SailCore
import Speech

public enum VoicePhase: String, Sendable {
    case quiet, allowing, hearing, converting, failed
    public var active: Bool { [.allowing, .hearing, .converting].contains(self) }
}

/// Used by the audio render callback only. Never dispatch microphone buffers, retain them
/// in the UI or write them to a file. The callback to the main actor contains only RMS.
private final class AudioFeed: @unchecked Sendable {
    let request: SFSpeechAudioBufferRecognitionRequest
    let update: @Sendable (Double, TimeInterval) -> Void
    private let guardLock = NSLock()
    private var open = true
    init(request: SFSpeechAudioBufferRecognitionRequest, update: @escaping @Sendable (Double, TimeInterval) -> Void) {
        self.request = request
        self.update = update
    }
    func send(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        let result = LevelReading(buffer)?.rms ?? 0
        guardLock.lock()
        if open { request.append(buffer) }
        guardLock.unlock()
        update(result, ProcessInfo.processInfo.systemUptime)
    }
    func finish() {
        guardLock.lock()
        if open {
            open = false
            request.endAudio()
        }
        guardLock.unlock()
    }
}

@MainActor public final class VoiceInput: ObservableObject {
    @Published public private(set) var phase: VoicePhase = .quiet
    @Published public private(set) var style: ListenStyle = .sentence
    @Published public private(set) var message = ""
    @Published public private(set) var draft = ""
    @Published public private(set) var level: Double = 0
    @Published public private(set) var onlineAllowed = false
    public var onChange: (() -> Void)?
    public var deliver: ((Utterance, ListenStyle) -> Void)?
    package var onVoiceExit: ((VoiceCommandAliases.Action) -> Void)?
    public var willListen: (() -> Void)?
    public var allowDelivery: ((Utterance, ListenStyle) -> Bool)?
    public var live: Bool { phase.active }
    public var continuous: Bool { live && style == .continuous }
    private var policy = ListeningPolicy()
    private var aliases = VoiceCommandAliases()
    private var microphoneID: String?
    private var session = UUID()
    private var cycle = UUID()
    private var recognition: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var capture: AVAudioEngine?
    private var feed: AudioFeed?
    private var window = PhraseWindow()
    private var wallClock = Date()
    private var startTime = 0.0
    private var ticker: Task<Void, Never>?
    private var operation: Task<Void, Never>?
    private var routeObserver: NSObjectProtocol?
    private var cloud: CloudVoice?
    private var secret = ""
    private var channel: SailCore.SpeechChannel?
    private var prefix = PreRoll()
    private var packets: VoiceSampleQueue?
    private var remoteBytes = 0
    private var completeRecording = Data()
    private var conversion: Task<Void, Never>?
    private var sawFrames = false
    public var isRemote: Bool { cloud != nil && live }
    private var hypothesis = ""
    private var holds = HeldUtterances()
    private var decoders = [UUID:VoiceInput]()
    private var pressed:UUID?
    private var earlyFinal:Utterance?
    public var canPressAgain:Bool {
        style == .hold && !holds.isEmpty && pressed == nil && phase == .converting
    }
    public var interruption: (() -> Void)?
    public var uncertain: (([String]) -> Void)?
    private var local: LocalTranscription?
    private var analysis: Task<Void, Never>?
    private var attempts = 0
    private var ticked = 0.0

    public init() {}

    public static var micStatus: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }
    public static var speechStatus: SFSpeechRecognizerAuthorizationStatus { SFSpeechRecognizer.authorizationStatus() }
    public static func allowMic() async -> Bool {
        if micStatus != .notDetermined { return micStatus == .authorized }
        return await AVCaptureDevice.requestAccess(for: .audio)
    }
    public static func allowSpeech() async -> Bool {
        if speechStatus != .notDetermined { return speechStatus == .authorized }
        return await withCheckedContinuation { completion in
            SFSpeechRecognizer.requestAuthorization { result in completion.resume(returning: result == .authorized) }
        }
    }

    public func start(
        _ input: ListenStyle, policy: ListeningPolicy, cloud: CloudVoice? = nil, microphoneID: String? = nil,
        aliases: VoiceCommandAliases = .init()
    ) {
        if input == .hold {
            if pressed != nil { return }
            if !canPressAgain {
                reset()
                self.aliases = aliases
            }
            startPress(policy:policy,cloud:cloud,microphoneID:microphoneID)
            return
        }
        startSingle(input,policy:policy,cloud:cloud,microphoneID:microphoneID,aliases:aliases)
    }

    private func startPress(policy:ListeningPolicy,cloud:CloudVoice?,microphoneID:String?) {
        guard holds.count < 8 else { fail("同时等待的语音超过 8 段，本组未执行。"); return }
        if holds.isEmpty { willListen?() }
        style = .hold
        self.cloud = cloud
        let id = holds.reserve()
        pressed = id
        let child = VoiceInput()
        decoders[id] = child
        child.onChange = { [weak self,weak child] in
            guard let self, let child, self.decoders[id] === child else { return }
            if child.phase == .failed { self.fail(child.message); return }
            if child.phase == .quiet {
                // A decoder first shuts down and only then emits its result.
                // Let that synchronous callback consume the ticket.
                Task { @MainActor [weak self] in
                    guard let self, self.decoders[id] != nil, self.pressed != id else { return }
                    self.completePress(id,words:nil)
                }
            } else if self.pressed == id {
                self.level = child.level
                self.onlineAllowed = child.onlineAllowed
                self.draft = child.draft
                self.state(child.phase,child.message)
            }
        }
        child.interruption = { [weak self] in self?.interruption?() }
        child.onVoiceExit = { [weak self] command in
            guard let self, decoders[id] != nil else { return }
            // Never concatenate a control with text from another press.
            cancel()
            onVoiceExit?(command)
        }
        child.deliver = { [weak self] words,_ in
            guard let self, decoders[id] != nil else { return }
            if pressed == id && !HeldUtterances.isStop(words.words) {
                earlyFinal = words
            } else { completePress(id,words:words) }
        }
        child.uncertain = { [weak self] options in
            guard let self, self.decoders[id] != nil else { return }
            self.cancel()
            self.uncertain?(options)
        }
        child.startSingle(.hold,policy:policy,cloud:cloud,microphoneID:microphoneID,aliases:aliases)
    }

    private func completePress(_ id:UUID,words:Utterance?) {
        guard decoders.removeValue(forKey:id) != nil else { return }
        let ready:Utterance?
        if let words { ready = holds.accept(words,for:id) }
        else { ready = holds.remove(id) }
        if let ready {
            let allowed = allowDelivery?(ready,.hold) ?? true
            cancel()
            if allowed { deliver?(ready,.hold) }
        } else if holds.isEmpty { cancel() }
        else if pressed == nil { state(.converting,"正在按顺序核对语音…") }
    }

    private func startSingle(_ input:ListenStyle, policy:ListeningPolicy,cloud:CloudVoice?,microphoneID:String?,
                             aliases:VoiceCommandAliases) {
        reset()
        self.aliases = aliases
        self.microphoneID = microphoneID
        self.cloud = cloud
        self.policy = policy
        style = input
        attempts = 0
        let current = session
        state(.allowing, "检查语音权限…")
        operation = Task { [weak self] in
            let mic = await Self.allowMic()
            guard let self, current == session else { return }
            guard mic else {
                fail("请在系统设置中允许声帆使用麦克风。")
                return
            }
            if let cloud {
                do {
                    let key = try await cloud.credential()
                    guard current == session else { return }
                    try SailCore.SpeechChannel.validateKey(key)
                    secret = key
                    listen()
                } catch {
                    guard current == session else { return }
                    fail(error.localizedDescription)
                }
                return
            }
            let speech = await Self.allowSpeech()
            guard current == session else { return }
            guard speech else {
                fail("请在系统设置中打开语音识别权限。")
                return
            }
            listen()
        }
    }
    public func finish() {
        if let id = pressed, let child = decoders[id] {
            pressed = nil
            level = 0
            if let earlyFinal {
                self.earlyFinal = nil
                completePress(id,words:earlyFinal)
            } else {
                state(.converting,"正在核对语音…")
                child.finish()
                if decoders[id] != nil && !child.live { completePress(id,words:nil) }
            }
            return
        }
        if phase == .allowing {
            cancel()
        } else if phase == .hearing {
            if capture == nil { cancel() } else { finishAudio() }
        }
    }
    public func cancel() {
        reset()
        state(.quiet, "")
    }

    private func state(_ phase: VoicePhase, _ text: String) {
        self.phase = phase
        message = text
        onChange?()
    }
    private func fail(_ error: String) {
        reset()
        state(.failed, error)
    }
    private func reset() {
        let retired = decoders
        decoders.removeAll()
        pressed = nil
        earlyFinal = nil
        holds = HeldUtterances()
        aliases = VoiceCommandAliases()
        for child in retired.values { child.cancel() }
        session = UUID()
        operation?.cancel()
        operation = nil
        haltCycle()
        draft = ""
        hypothesis = ""
        onlineAllowed = false
        cloud = nil
        microphoneID = nil
        secret = ""
    }
    private func haltCycle() {
        cycle = UUID()
        ticker?.cancel()
        ticker = nil
        stopRecording()
        analysis?.cancel()
        analysis = nil
        local?.cancel()
        local = nil
        conversion?.cancel()
        conversion = nil
        completeRecording = Data()
        channel?.close()
        channel = nil
        prefix = PreRoll()
        remoteBytes = 0
        sawFrames = false
        recognition?.cancel()
        recognition = nil
        recognizer = nil
    }
    private func stopRecording() {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        if let engine = capture {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        capture = nil
        feed?.finish()
        feed = nil
        level = 0
        packets = nil
    }

    private func listen() {
        haltCycle()
        willListen?()
        window = PhraseWindow()
        draft = ""
        hypothesis = ""
        ticked = 0
        if cloud != nil {
            recordPackets()
            return
        }
        if policy.decoder != .system {
            #if compiler(>=6.2)
                if #available(macOS 26.0, *) {
                    beginLocal()
                    return
                }
            #endif
            fail("当前版本请在「语音与快捷键」改用系统听写。")
            return
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: policy.language)) else {
            fail("系统不支持这门语言，请在语音设置中切换。")
            return
        }
        self.recognizer = recognizer
        onlineAllowed = policy.appleNetwork && style != .continuous
        guard recognizer.supportsOnDeviceRecognition || onlineAllowed else {
            fail("当前语言的本机识别不可用。请下载系统听写语言，或为单次识别允许 Apple 在线服务。连续聆听仅使用本机识别。")
            return
        }
        guard recognizer.isAvailable else {
            fail("系统语音识别暂不可用，请检查听写设置或稍后重试。")
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = !onlineAllowed
        request.shouldReportPartialResults = true
        request.addsPunctuation = style == .dictation
        request.taskHint = style == .dictation ? .dictation : .unspecified
        request.contextualStrings = policy.contextualWords
        let route: MicrophoneRoute
        do { route = try MicrophoneRoute(microphoneID) } catch {
            fail(error.localizedDescription)
            return
        }
        let engine = route.engine
        let input = engine.inputNode
        let token = cycle
        let feed = AudioFeed(request: request) { [weak self] rms, time in
            Task { @MainActor [weak self] in self?.measure(rms, at: time, token: token) }
        }
        self.feed = feed
        capture = engine
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in feed.send(buffer) }
        wallClock = Date()
        startTime = ProcessInfo.processInfo.systemUptime
        recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let done = result?.isFinal == true
            let code = (error as NSError?)?.code
            Task { @MainActor [weak self] in
                self?.receive(text, done: done, code: code, token: token)
            }
        }
        do {
            try route.start()
        } catch {
            fail(error.localizedDescription)
            return
        }
        monitor(engine, token: token)
    }

    private func monitor(_ engine: AVAudioEngine, token: UUID) {
        routeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.cycle == token else { return }
                if self.microphoneID != nil || self.cloud != nil || self.local != nil {
                    self.fail("录音设备改变，已停止聆听。请检查设备后重新开始。")
                } else {
                    self.recover("音频设备已切换，本句未执行。")
                }
            }
        }
        let service = cloud == nil ? "" : "在线 · "
        switch style {
        case .hold: state(.hearing, service + "松开快捷键就会识别")
        case .sentence: state(.hearing, service + "请说出要做的事")
        case .continuous: state(.hearing, service + "等待「\(policy.wake)」唤醒")
        case .dictation: state(.hearing, service + "正在听写到输入框")
        }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                guard let self, cycle == token else { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - startTime
                if elapsed >= 2.8 && !sawFrames {
                    recover("麦克风没有送来音频。请检查输入设备。")
                    return
                }
                if cloud != nil && (channel != nil || !completeRecording.isEmpty) && style != .hold
                    && style != .dictation,
                    let last = window.pulse, elapsed - last >= policy.silence
                {
                    finishAudio()
                    return
                }
                if cloud?.service == .deepSeek && (style == .hold || style == .dictation) {
                    if elapsed >= 600 { fail("单次录音达到 10 分钟，已停止。请分段说。"); return }
                    continue
                }
                guard let end = window.end(at: elapsed, mode: style, silence: policy.silence) else { continue }
                if end == .timeout {
                    fail("单次录音超过 48 秒，请分几次说。本句没有执行。")
                    return
                }
                finishAudio()
                return
            }
        }
    }

    private func measure(_ rms: Double, at time: TimeInterval, token: UUID) {
        guard token == cycle, phase == .hearing else { return }
        sawFrames = true
        let next = window.level(rms, at: max(0, time - startTime))
        if time - ticked > 0.045 {
            ticked = time
            level = max(next, level * 0.67)
        }
    }
    private func finishAudio() {
        ticker?.cancel()
        let source = packets
        let active = cycle
        stopRecording()
        if let source {
            do {
                for frame in try source.take(final: true) {
                    routeAudio(frame, token: active)
                }
            } catch {
                fail(error.localizedDescription)
                return
            }
        }
        guard active == cycle else { return }
        level = 0
        state(.converting, "正在核对语音…")
        local?.finish()
        if let cloud {
            switch cloud.service {
            case .openAI:
                guard let channel, remoteBytes >= VoiceWire.rate / 5 else {
                    noWords()
                    return
                }
                channel.commit()
            case .deepSeek:
                guard completeRecording.count >= VoiceWire.rate / 5 else {
                    noWords()
                    return
                }
                let record = completeRecording
                let key = secret
                completeRecording = Data()
                conversion = Task { [weak self] in
                    guard let self, cycle == active, !Task.isCancelled else { return }
                    do {
                        let perSecond = VoiceWire.rate * 2
                        try cloud.debit((record.count + perSecond - 1) / perSecond)
                        let text = try await FileTranscription.convert(record, key: key) { [weak self] seconds in
                            guard let self, self.cycle == active, !Task.isCancelled else { throw CancellationError() }
                            try cloud.debit(seconds)
                        }
                        guard cycle == active, !Task.isCancelled, phase == .converting else { return }
                        receive(text, done: true, code: nil, token: active)
                    } catch {
                        guard cycle == active, !Task.isCancelled else { return }
                        fail(error.localizedDescription)
                    }
                }
            }
        }
        let token = cycle
        let limit = cloud == nil ? 5 : cloud?.service == .deepSeek ? 84 : 14
        ticker = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(limit)) } catch { return }
            guard let self, cycle == token else { return }
            if !window.heardText { noWords() } else { recover("未收到最终转写，本句没有执行。") }
        }
    }

    private func receive(_ text: String?, done: Bool, code: Int?, token: UUID) {
        guard token == cycle else { return }
        if let text = text?.trimmed.nilIfEmpty, text != hypothesis {
            window.caption(at: ProcessInfo.processInfo.systemUptime - startTime)
            hypothesis = text
            let visible = policy.visibleDraft(text, style: style)
            if !done && code == nil && policy.interrupts(text, style: style) { interruption?() }
            guard token == cycle else { return }
            if visible != draft {
                draft = visible
                onChange?()
            }
        }
        if let code {
            if code == 1110 || !window.heardText && phase == .converting && !window.audible {
                noWords()
            } else {
                recover("语音识别中断（\(code)）。这一句没有执行。")
            }
            return
        }
        guard done else { return }
        // Never turn an earlier partial into a command when the final result is empty.
        guard let final = text?.trimmed.nilIfEmpty else {
            noWords()
            return
        }
        let since = wallClock + (window.onset ?? 0)
        let voice = Utterance(final, began: since)
        let accepted = aliases.route(voice, policy:policy, style:style)
        let permitted: Bool
        if case .words(let phrase) = accepted { permitted = allowDelivery?(phrase,style) ?? true }
        else { permitted = true }
        let current = style
        attempts = 0
        if style == .continuous { restart(after: 130) } else { cancel() }
        guard permitted, let accepted else { return }
        switch accepted {
        case .words(let phrase): deliver?(phrase,current)
        case .control(let command): onVoiceExit?(command)
        }
    }

    private func noWords() {
        if style == .continuous {
            if ProcessInfo.processInfo.systemUptime - startTime < 1 {
                recover("系统未能持续聆听，请检查麦克风。")
            } else {
                attempts = 0
                restart(after: 180)
            }
        } else {
            fail(window.audible ? "听到了声音，没有识别出完整语句。请靠近麦克风重试。" : "没听到声音。请检查麦克风和系统输入音量。")
        }
    }
    private func recover(_ error: String) {
        guard style == .continuous && attempts < 2 else {
            fail(error)
            return
        }
        attempts += 1
        restart(after: attempts * 700)
    }
    private func restart(after ms: Int) {
        haltCycle()
        draft = ""
        hypothesis = ""
        let current = session
        state(.hearing, (cloud == nil ? "" : "在线 · ") + "等待「\(policy.wake)」唤醒")
        operation = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(ms)) } catch { return }
            guard let self, current == session else { return }
            listen()
        }
    }
}

extension VoiceInput {
    fileprivate func recordPackets() {
        let route: MicrophoneRoute
        do { route = try MicrophoneRoute(microphoneID) } catch {
            fail(error.localizedDescription)
            return
        }
        let engine = route.engine
        let node = engine.inputNode
        let native = node.outputFormat(forBus: 0)
        let source: VoiceSampleQueue
        do { source = try VoiceSampleQueue(input: native, rate: local == nil ? VoiceWire.rate : 16000) } catch {
            fail(error.localizedDescription)
            return
        }
        let token = cycle
        capture = engine
        packets = source
        onlineAllowed = cloud != nil
        node.installTap(onBus: 0, bufferSize: 2048, format: nil) { [weak self] frame, _ in
            source.push(frame)
            Task { @MainActor [weak self] in
                guard let self, self.cycle == token, self.phase == .hearing else { return }
                do {
                    for packet in try source.take() { self.routeAudio(packet, token: token) }
                } catch { self.fail(error.localizedDescription) }
            }
        }
        wallClock = Date()
        startTime = ProcessInfo.processInfo.systemUptime
        do {
            try route.start()
            monitor(engine, token: token)
        } catch { fail(error.localizedDescription) }
    }
    fileprivate func routeAudio(_ block: MonoConverter.Block, token: UUID) {
        guard token == cycle else { return }
        measure(block.rms, at: block.time, token: token)
        if let local {
            do { try local.push(block.data) } catch { fail(error.localizedDescription) }
            return
        }
        guard let cloud else { return }
        let chunks = prefix.add(block.data, begin: window.audible)
        guard !chunks.isEmpty else { return }
        do {
            if cloud.service == .deepSeek {
                for part in chunks {
                    guard completeRecording.count + part.count <= FileTranscription.maximum else {
                        throw SailError("本句语音太长，录音已丢弃。")
                    }
                    completeRecording.append(part)
                }
                return
            }
            if channel == nil {
                let link = try SailCore.SpeechChannel(key: secret, policy: policy)
                channel = link
                link.partial = { [weak self] text in
                    guard let self, self.cycle == token else { return }
                    self.receive(text, done: false, code: nil, token: token)
                }
                link.complete = { [weak self] text in
                    guard let self, self.cycle == token, self.phase == .converting else { return }
                    self.receive(text, done: true, code: nil, token: token)
                }
                link.failed = { [weak self] error in
                    guard let self, self.cycle == token else { return }
                    self.fail(error)
                }
            }
            for packet in chunks {
                // Debit in whole seconds, rounded up per utterance, before entering the network queue.
                let count = remoteBytes + packet.count
                let second = VoiceWire.rate * 2
                let charge = (count + second - 1) / second - (remoteBytes + second - 1) / second
                if charge > 0 { try cloud.debit(charge) }
                try channel?.feed(packet)
                remoteBytes = count
            }
        } catch { fail(error.localizedDescription) }
    }
}

#if compiler(>=6.2)
    @available(macOS 26.0, *)
    extension VoiceInput {
        private func beginLocal() {
            let token = cycle
            let settings = policy
            let mode = style
            state(.allowing, "准备本机语音模型…")
            operation = Task { [weak self] in
                do {
                    let decoder = try await LocalStreaming(policy: settings, style: mode)
                    guard let self, token == cycle, !Task.isCancelled else {
                        decoder.cancel()
                        return
                    }
                    self.local = decoder
                    self.analysis = Task { [weak self] in
                        do {
                            let (first, second) = try await decoder.listen { [weak self] partial in
                                guard let self, token == self.cycle, self.phase == .hearing else { return }
                                self.receive(partial, done: false, code: nil, token: token)
                            }
                            guard let self, token == self.cycle, !Task.isCancelled, self.phase == .converting else {
                                return
                            }
                            if let second {
                                switch self.aliases.compare(first, second, policy: settings, style: mode) {
                                case .accept(let original): self.receive(original, done: true, code: nil, token: token)
                                case .ignore:
                                    if mode == .continuous { self.restart(after: 130) } else { self.noWords() }
                                case .review(let results):
                                    if let report = self.uncertain {
                                        self.cancel()
                                        report(results)
                                    } else {
                                        self.fail("两次识别结果不同，未提交指令。请重新说一次。")
                                    }
                                }
                            } else {
                                self.receive(first, done: true, code: nil, token: token)
                            }
                        } catch {
                            guard let self, token == self.cycle, !Task.isCancelled else { return }
                            self.fail("本机语音识别未完成，已丢弃本句。请检查听写语言或改用系统听写。")
                        }
                    }
                    self.recordPackets()
                } catch {
                    guard let self, token == cycle, !Task.isCancelled else { return }
                    fail(error.localizedDescription)
                }
            }
        }
    }
#endif
