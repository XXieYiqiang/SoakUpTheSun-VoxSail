import AppKit
import MacBridge
import SailCore
import SwiftUI

struct CallSummary: View {
    var level: Double
    var sharing: Bool
    var mode: String
    var watching: Bool
    var time: String
    var reply: String
    var warning: Bool
    var pause: (() -> Void)?
    var stop: () -> Void
    var edit: (() -> Void)?
    var cancelTask: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 7) {
            VoicePulse(level: level, active: sharing).frame(minWidth: 24, maxWidth: 80).clipped()
            Text(sharing ? mode : "正在连接…").font(.system(size: 13, weight: .semibold))
            if watching { Image(systemName: "display").foregroundStyle(Color.lagoon).help("正在共享画面") }
            Spacer(minLength: 0)
            Text(time).monospacedDigit().guideText(12)
            if sharing, let edit {
                CircleButton(symbol: "square.and.pencil", title: "结束并编辑", size: 26, action: edit)
            }
            if let pause { CircleButton(symbol: "pause.fill", title: "暂停任务", size: 26, action: pause) }
            if let cancelTask {
                CircleButton(symbol:"xmark.circle", title:"停止当前任务，保持对话", size:26, action:cancelTask)
            }
            CircleButton(symbol: "stop.fill", title: "结束共享", color: .danger, size: 28, action: stop)
        }
        if sharing && !reply.isEmpty {
            Text(reply).lineLimit(warning ? 3 : 2).truncationMode(warning ? .tail : .head)
                .foregroundStyle(warning ? Color.sunset : Color.bodyInk).help(reply)
        }
    }

    static func feedback(phase: TravelPhase, status: String, showResult: Bool, hint: String,
                         caption: String, prompt: String?, automatic: Bool = false) -> String {
        if phase == .question || showResult && phase == .failed { return status }
        if phase == .paused { return hint.isEmpty ? status : hint }
        if automatic { return hint }
        if showResult && phase == .finished { return status }
        if !caption.isEmpty { return caption }
        if !hint.isEmpty { return hint }
        return phase.active ? "" : prompt ?? ""
    }
}

struct DuplexDock: View {
    @ObservedObject var studio: Studio
    @ObservedObject var call: ScreenCall
    @ObservedObject var nav: Navigator
    @LocalState private var reviewing: UUID?

    private var pauseAction: (() -> Void)? {
        guard nav.running || nav.awaitingSpeechRevision, nav.checkpoint == nil else { return nil }
        return { studio.pauseLiveTask() }
    }

    private var reply: String {
        if studio.interpretation != nil || studio.understanding || nav.checkpoint != nil { return "" }
        if studio.requestedRight != nil { return studio.voiceHint }
        if studio.showVoiceResult, nav.phase == .finished, let finding = nav.finding { return finding }
        return CallSummary.feedback(phase: nav.phase, status: nav.status, showResult: studio.showVoiceResult,
            hint: studio.voiceHint, caption: call.caption, prompt: call.hearing ? nil : call.responsePrompt,
            automatic: call.operating && studio.preferences.mode == .automatic)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            CallSummary(level: call.inputLevel, sharing: call.state == .sharing, mode: studio.preferences.mode.title,
                watching: call.watching, time: call.timeLabel, reply: reply,
                warning: nav.phase == .failed && studio.showVoiceResult,
                pause: pauseAction,
                stop: { call.stop() },
                edit: studio.assistsLocally && studio.interpretation == nil && !call.draft.isEmpty
                    ? { studio.useCallDraft() } : nil,
                cancelTask: nav.running ? { studio.stopLiveTask(clearMarks:false) } : nil)
            if call.state == .sharing {
                if let hint = call.serviceHint { NoteLine(hint, warning: true) }
                if let hint = call.microphoneHint { NoteLine(hint, warning: true) }
                if call.waitingForWindow && nav.phase != .failed { NoteLine(call.notice, warning: false) }
                tasks
            }
        }.padding(.horizontal, 14).padding(.vertical, 10)
    }
    @ViewBuilder private var tasks: some View {
        if let offer = studio.interpretation {
            let expanded = reviewing == offer.id
            Divider()
            HStack {
                Text(expanded ? offer.heading : offer.intent.label).rowTitle()
                Spacer()
                Button(expanded ? "收起指令" : "查看并核对") {
                    reviewing = expanded ? nil : offer.id
                    // Let SwiftUI lay out the details before the floating panel measures its height.
                    DispatchQueue.main.async { studio.uiRefresh?() }
                }.buttonStyle(PressStyle(.quiet, compact: true)).fixedSize()
            }
            if expanded {
                if !call.delegated.isEmpty && call.delegated != offer.words {
                    Text("模型理解  " + call.delegated).guideText(12).lineLimit(2)
                }
                Text(offer.words == call.heard ? "听写原话 · 请核对" : "模型理解 · 请核对").guideText(12)
                scrollable(offer.words)
            }
            HStack(spacing: 8) {
                Button("撤回") { studio.declineLocalOffer() }.buttonStyle(PressStyle(.flat, compact: true))
                Button("结束并编辑") { studio.useCallDraft() }.buttonStyle(PressStyle(.tinted, compact: true))
                Spacer()
                if expanded {
                    Button(offer.intent == .returnTo ? "核对并切回" : "核对并规划") { studio.confirmLocalOffer(offer.id) }
                        .buttonStyle(PressStyle(.strong, compact: true)).disabled(call.hearing)
                }
            }
        } else if !studio.understanding, let step = nav.checkpoint {
            Divider()
            scrollable(describe(step))
            Text(step.app + "  ·  " + step.why).guideText(12).lineLimit(3)
            HStack {
                Button("暂停") { studio.pauseLiveTask() }.buttonStyle(PressStyle(.flat, compact: true))
                Spacer()
                Button(nav.phase == .guiding ? "我做好了" : "确认这一步") { studio.acceptLocalStep(step.id) }
                    .buttonStyle(PressStyle(.strong, compact: true)).disabled(call.hearing)
            }
        } else if let right = studio.requestedRight {
            Button("申请" + right.title) { studio.requestDeviceAccess(right) }.buttonStyle(
                PressStyle(.tinted, compact: true))
        }
        if nav.phase == .question && !nav.parked.isEmpty {
            Text("已暂存  " + nav.parked.map { "\($0.number) · " + ($0.nickname ?? $0.app) }.joined(separator: "    "))
                .guideText(12).lineLimit(2)
        }
    }

    @ViewBuilder private func scrollable(_ words: String) -> some View {
        if words.count > 72 {
            ScrollView { Text(words).font(.system(size: 14)).frame(maxWidth: .infinity, alignment: .leading) }.frame(
                height: 85)
        } else {
            Text(words).font(.system(size: 14, weight: .medium)).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func describe(_ prompt: Checkpoint) -> String {
        if case .text(let input) = prompt.item.action { return "输入「\(input)」" }
        if let target = prompt.item.target { return prompt.item.action.label + "「" + target + "」" }
        return prompt.item.action.label
    }
}

struct DuplexPane: View {
    @ObservedObject var studio: Studio
    @ObservedObject var call: ScreenCall
    @ObservedObject var access: PermissionBook
    @ObservedObject var nav: Navigator
    @LocalState private var settings = false
    private var guideOnly: Bool { studio.preferences.guideOnly == true }
    private var video: Bool { studio.preferences.guideVideo ?? true }
    private var options: DuplexOptions { studio.preferences.privateOptions ?? DuplexOptions() }
    private var displayID: UInt32? { options.screen ?? studio.preferences.selectedDisplay ?? studio.monitors.first?.id }
    private var display: Monitor? { studio.monitors.first { $0.id == displayID } }
    private var needsVideo: Bool { !guideOnly || video }
    private var missing: Capability? {
        if !access.allowed.contains(.mic) { return .mic }
        if needsVideo && !access.allowed.contains(.capture) { return .capture }
        return nil
    }
    private var controlRight: Capability? {
        guard !guideOnly, studio.preferences.mode != .coach else { return nil }
        return [Capability.accessibility, .listen].first { !access.allowed.contains($0) }
    }
    private var label: String {
        if call.active { return "结束对话" }
        if !studio.preferences.model.enabled { return "设置 API 密钥" }
        if let missing { return "允许" + missing.title }
        if needsVideo && display == nil { return "选择显示器" }
        return "开始对话"
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("实时对话").font(.system(size: 18, weight: .semibold))
                Spacer()
                if call.active { Text(call.timeLabel).monospacedDigit().foregroundStyle(Color.lagoon) }
                Button {
                    settings.toggle()
                } label: {
                    Label("对话设置", systemImage: "slider.horizontal.3")
                }.buttonStyle(PressStyle(.quiet, compact: true)).popover(isPresented: $settings, arrowEdge: .bottom) {
                    preferences
                }.disabled(call.active)
            }.padding(.horizontal, 32).padding(.vertical, 12)
            GeometryReader { geo in
                ScrollView {
                    VStack(spacing: 17) {
                        Spacer(minLength: 18)
                        if call.active {
                            Image(systemName: "waveform").font(.system(size: 30)).foregroundStyle(Color.lagoon)
                            Text(call.notice).rowTitle()
                            if !call.caption.isEmpty { Text(call.caption).lineLimit(4) }
                        } else {
                            Image(systemName: "waveform").font(.system(size: 34, weight: .medium))
                                .foregroundStyle(
                                    LinearGradient(
                                        colors: [Color.tide, Color.lagoon], startPoint: .leading, endPoint: .trailing))
                            Text("想做什么？").font(.system(size: 25, weight: .semibold))
                            CommandBox(studio: studio, voice: studio.voice)
                            VoiceOptions(studio: studio)
                            if let row = studio.suggestedReturn { ReturnHint(task: row) }
                            if !studio.notice.isEmpty { NoteLine(studio.notice, warning: true) }
                            if nav.trip == nil && nav.phase == .failed { NoteLine(nav.status, warning: true) }
                            if nav.trip != nil && nav.phase != .ready { HomeRun(studio: studio, nav: nav) }
                            if !nav.parked.isEmpty { PausedWork(studio: studio, nav: nav) }
                        }
                        Button {
                            start()
                        } label: {
                            Label(
                                label,
                                systemImage: call.active
                                    ? "stop.fill" : studio.preferences.model.enabled ? "waveform" : "key")
                        }.buttonStyle(PressStyle(call.active ? .stop : .strong))
                            .disabled(
                                !call.active && (!studio.canStartOperator || access.requesting != nil)
                                    && !studio.preview)
                        Text(
                            guideOnly
                                ? (video ? "仅提供建议 · 共享屏幕和麦克风" : "仅语音对话 · 共享麦克风")
                                : "开始后共享\(display?.label ?? "所选屏幕")和麦克风"
                        )
                        .guideText(12)
                        if studio.preferences.model.enabled {
                            let voice = studio.preferences.realtime
                            let plan = studio.preferences.model
                            let origin = (try? voice.endpoint().host) ?? ""
                            let target = (try? plan.endpoint().host) ?? ""
                            let planHost = origin == target ? "" : " · " + target
                            let planSuffix = guideOnly ? "" : "   /   " + plan.model + planHost
                            Text(voice.model + " · " + origin + planSuffix)
                                .guideText(11).multilineTextAlignment(.center)
                        }
                        if studio.preferences.mode == .automatic {
                            Text(guideOnly ? "文字指令仍使用自动操作。" : "自动操作会直接执行发送、删除等指令。").guideText(12)
                        }
                        if let right = controlRight, !call.active, studio.preferences.model.enabled {
                            Button("代为操作还需要" + right.title + "权限") { access.ask(right) }.buttonStyle(.link)
                        }
                        Spacer(minLength: 36)
                    }.frame(maxWidth: 620).frame(maxWidth: .infinity, minHeight: geo.size.height)
                        .padding(.horizontal, 32)
                }
            }
        }.onAppear { access.refresh() }
    }
    private func start() {
        if call.active {
            call.stop()
            return
        }
        if !studio.preferences.model.enabled {
            studio.open(.model)
            return
        }
        access.refresh()
        if let right = missing {
            access.ask(right)
            return
        }
        if needsVideo && display == nil {
            settings = true
            return
        }
        if guideOnly {
            studio.startCall(mon: video ? display : nil, duration: options.duration)
        } else if let display {
            studio.startOperator(screen: display, duration: options.duration)
        }
    }
    private var preferences: some View {
        VStack(alignment: .leading, spacing: 16) {
            Toggle("实时通话仅提供建议", isOn: Binding(get: { guideOnly }, set: { studio.preferences.guideOnly = $0 }))
            if guideOnly { Toggle("共享屏幕", isOn: Binding(get: { video }, set: { studio.preferences.guideVideo = $0 })) }
            if needsVideo {
                Picker(
                    "显示器",
                    selection: Binding(
                        get: { displayID },
                        set: { id in
                            var value = options
                            value.screen = id
                            studio.preferences.privateOptions = value
                            studio.preferences.selectedDisplay = id
                        })
                ) {
                    if display == nil { Text("请选择").tag(UInt32?.none) }
                    ForEach(studio.monitors, id: \.id) { Text($0.label).tag(Optional($0.id)) }
                }
            }
            Picker(
                "通话时长",
                selection: Binding(
                    get: { options.duration },
                    set: { duration in
                        var value = options
                        value.duration = duration
                        studio.preferences.privateOptions = value
                    })
            ) {
                Text("不限时").tag(0)
                ForEach([30, 60, 120, 180, 300], id: \.self) { n in Text(n == 30 ? "30 秒" : "\(n/60) 分钟").tag(n) }
            }
            if !guideOnly, studio.preferences.realtime.wire == .live, CallTransport.nativeAvailable {
                Picker("媒体通道", selection: $studio.preferences.callTransport) {
                    Text("系统（推荐）").tag(CallTransport.system)
                    Text("原生 UDP").tag(CallTransport.native)
                }
                if studio.preferences.callTransport == .native {
                    Text("网络需要允许 UDP。连接失败时可切回系统通道。").guideText(12)
                }
            }
            Button("麦克风与快捷键") {
                settings = false
                studio.open(.voice)
            }.buttonStyle(.link)
            Text("通话会产生 API 费用。请避开敏感信息。").guideText(12)
        }.padding(20).frame(width: 310)
    }
}
