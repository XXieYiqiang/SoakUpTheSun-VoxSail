import MacBridge
import SailCore
import SwiftUI

struct SettingsGroup<Content: View>: View {
    var heading: String
    @ViewBuilder var content: Content
    init(_ heading: String, @ViewBuilder content: () -> Content) {
        self.heading = heading
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Subhead(heading)
            VStack(alignment: .leading, spacing: 15) { content }
                .padding(.horizontal, 18).padding(.vertical, 17).frame(maxWidth: .infinity, alignment: .leading).card(
                    corner: 15)
        }
    }
}
struct OptionLine<Control: View>: View {
    var title: String
    var hint: String?
    @ViewBuilder var control: Control
    init(_ label: String, _ hint: String? = nil, @ViewBuilder control: () -> Control) {
        title = label
        self.hint = hint
        self.control = control()
    }
    var body: some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).rowTitle()
                if let hint { Text(hint).guideText(12.5) }
            }
            Spacer(minLength: 0)
            control
        }
    }
}
struct SwitchLine: View {
    var title: String
    var hint: String?
    @Binding var flag: Bool
    init(_ label: String, _ hint: String? = nil, on: Binding<Bool>) {
        title = label
        self.hint = hint
        _flag = on
    }
    var body: some View {
        OptionLine(title, hint) {
            Toggle(title, isOn: $flag).toggleStyle(.switch).labelsHidden().controlSize(.small)
        }
    }
}
struct AccessView: View {
    @ObservedObject var studio: Studio
    @ObservedObject var book: PermissionBook
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 23) {
                PageTitle("系统权限", "按要使用的功能分别授权，可随时在 macOS 系统设置中撤销。") {
                    Button {
                        book.refresh()
                    } label: {
                        Label("重新检查", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(PressStyle(.outline, compact: true))
                }
                LabCard(studio: studio, lab: studio.lab, book: book)
                SettingsGroup("说出指令") {
                    row(.mic)
                    Divider()
                    row(.speech)
                }
                SettingsGroup("看屏与操作") {
                    row(.capture)
                    Divider()
                    row(.accessibility)
                    Divider()
                    row(.listen)
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("当前应用 · " + book.appName).rowTitle()
                        Spacer()
                        Button("在访达中显示") { book.locateApp() }.buttonStyle(PressStyle(.outline, compact: true))
                    }
                    NoteLine("授权后仍显示未开启时，请在系统设置里核对是否添加了当前版本。若列表里是旧版，请移除旧条目，再添加这份应用。按系统提示退出并重新打开。")
                    HStack(spacing: 5) {
                        Text("还没准备好授权？").foregroundStyle(Color.subtle)
                        Button("返回实时对话") { studio.open(.live) }.buttonStyle(PressStyle(.flat, compact: true))
                    }
                }
            }.dashboardBody()
        }.onAppear { book.refresh() }
    }
    func row(_ item: Capability) -> some View {
        let yes = book.allowed.contains(item)
        let tried = book.requested.contains(item)
        return HStack(spacing: 14) {
            PalletIcon(item.symbol, yes ? .lagoon : .tide, size: 38)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(item.title).rowTitle()
                    if yes {
                        Label("已开启", systemImage: "checkmark.circle.fill").font(.system(size: 11.5)).foregroundStyle(
                            Color.lagoon)
                    }
                }
                Text(item.why).guideText(12.5)
            }
            Spacer()
            Button(yes ? "管理" : tried ? "系统设置" : "请求权限") { book.ask(item) }
                .buttonStyle(PressStyle(yes ? .quiet : .tinted, compact: true)).disabled(
                    book.requesting != nil || studio.lab.running != nil)
        }
    }
}

struct VoiceSettings: View {
    @ObservedObject var studio: Studio
    @ObservedObject var voice: VoiceInput
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 23) {
                PageTitle("语音与快捷键", "你可以按住快捷键说话，也可以开启连续聆听。") {
                    Button(voice.continuous ? "结束聆听" : "开始连续聆听") {
                        if voice.continuous { voice.cancel() } else { studio.startVoice(.continuous) }
                    }.buttonStyle(PressStyle(voice.continuous ? .stop : .tinted, compact: true))
                }
                if voice.live || voice.phase == .failed {
                    HStack {
                        if voice.live { VoicePulse(level: voice.level, active: true) }
                        Text(voice.message).font(.system(size: 13)).foregroundStyle(
                            voice.live ? Color.lagoon : Color.sunset)
                        Spacer()
                        Button(voice.live ? "停止" : "前往权限") {
                            if voice.live { voice.cancel() } else { studio.open(.access) }
                        }.buttonStyle(PressStyle(.outline, compact: true))
                    }
                }
                MicrophoneSettings(studio: studio, check: studio.micCheck, access: studio.access)
                SettingsGroup("语音识别") {
                    OptionLine("识别语言", "语言包是否可用取决于系统听写设置。") {
                        Picker("识别语言", selection: $studio.preferences.language) {
                            Text("普通话（简体）").tag("zh-CN")
                            Text("粵語（香港）").tag("zh-HK")
                            Text("中文（臺灣）").tag("zh-TW")
                            Text("English (US)").tag("en-US")
                            Text("日本語").tag("ja-JP")
                        }.labelsHidden().frame(width: 172)
                    }
                    Divider()
                    OptionLine("连续聆听唤醒词", "唤醒词和指令连着说。至少三个字的完整唤醒词可提前暂停。单说「结束任务」可中止。紧急时用停止快捷键。") {
                        TextField("桌面助手", text: $studio.preferences.wake).inputShell(padding: 8).frame(width: 134)
                    }
                    OptionLine("停顿时长", "单句和连续模式遇到停顿后结束本句。") {
                        HStack {
                            Slider(value: $studio.preferences.silence, in: 0.6...2.8, step: 0.1).frame(width: 155)
                            Text(String(format: "%.1f 秒", studio.preferences.silence)).monospacedDigit().frame(
                                width: 49)
                        }
                    }
                    OptionLine("常用词", "多个词用逗号分开，最多 50 个。") {
                        TextField("例如  晴屿，周报，声帆", text: $studio.preferences.vocabulary)
                            .inputShell(padding: 8).frame(maxWidth: 310)
                    }
                    Divider()
                    if !studio.preferences.online.enabled {
                        #if compiler(>=6.2)
                            if #available(macOS 26.0, *) {
                                OptionLine("本机识别方式", "流式识别需要系统已有语言包。双重核对只直接提交两边一致的本机指令，其他内容先由你复核。听写到输入框使用单个识别器。") {
                                    Picker("本机识别方式", selection: $studio.preferences.localVoice) {
                                        ForEach(LocalVoiceMode.allCases) { Text($0.label).tag($0) }
                                    }.labelsHidden().frame(width: 172)
                                }
                            }
                        #endif
                        if studio.preferences.localVoice == .system {
                            SwitchLine(
                                "允许 Apple 在线识别", "允许系统将单次录音与常用词发给 Apple。Apple 连续模式和练习语音始终要求本机识别。",
                                on: $studio.preferences.allowCloudSpeech)
                        }
                    }
                    SwitchLine(
                        "说话时预览目标", "点按或标记前显示虚线圆环，找回任务前显示编号和进度。预览在本机完成。说完后重新核对，预览期间不会代你输入或切窗。",
                        on: $studio.preferences.previewWords)
                    SwitchLine("朗读完成结果", "在未开麦时读出结果，内容可能包含屏幕上的文字。", on: $studio.preferences.voiceReply)
                    NoteLine("语音选项在下次开启麦克风时生效。连续聆听需手动开始，退出时结束。")
                }.disabled(voice.live)
                VoiceServiceSettings(studio: studio, meter: studio.hub.meter)
                    .disabled(voice.live || studio.working)
                SettingsGroup("全局快捷键") {
                    SwitchLine("启用快捷键", "在其他应用处于前台时也可以使用。", on: $studio.preferences.enabledKeys)
                    OptionLine("按键组合") {
                        Picker("按键组合", selection: $studio.preferences.shortcuts) {
                            ForEach(ShortcutFamily.allCases) { family in Text(family.title).tag(family) }
                        }.labelsHidden().frame(width: 188)
                    }.disabled(!studio.preferences.enabledKeys)
                    Divider()
                    ForEach(ShortcutPurpose.allCases) { purpose in
                        HStack {
                            Text(purpose.label).foregroundStyle(Color.bodyInk)
                            Spacer()
                            if studio.conflicts.contains(purpose) { Flag("被占用", .sunset) }
                            KeyCap(studio.preferences.shortcuts.chord(purpose).display)
                        }
                    }
                    NoteLine("通话时一秒内连按两次 Esc 可停止任务并清除标注，仍会共享。用紧急停止快捷键或浮窗的结束按钮停止共享。")
                }.disabled(studio.working || voice.live)
                SettingsGroup("桌面操作") {
                    OptionLine("指针速度") {
                        Picker("指针速度", selection: $studio.preferences.pace) {
                            ForEach(Pace.allCases) { p in Text(p.title).tag(p) }
                        }.pickerStyle(.segmented).labelsHidden().frame(width: 218)
                    }
                    OptionLine("每个任务的步数上限") {
                        Stepper("\(studio.preferences.steps) 步", value: $studio.preferences.steps, in: 5...120, step: 5)
                    }
                    SwitchLine(
                        "本次运行核对短稿", "仅限从空白文本区开始的任务。切回时，用辅助功能在本机读取并比对原框中的一两个汉字。不支持时停止补写，退出后关闭。",
                        on: $studio.checksShortRanges)
                    SwitchLine("在内存中保留最近画面", "实时任务在内存中最多保留 40 张缩略图（合计 8 MB）。规划模型可回看本任务近 30 分钟的画面。关闭即清空。", on: $studio.preferences.keepPictures)
                    SwitchLine(
                        "让标注跟随目标", "在设定的时间内定期识屏。找不到目标时隐藏相应标注，清除标注即停止跟随。",
                        on: $studio.preferences.followMarks)
                    SwitchLine("显示操作指针", "自动操作通话期间持续标出鼠标位置，显示移动轨迹和点击落点。指引和逐步确认仍显示目标。", on: $studio.preferences.showIndicators)
                }.disabled(studio.working)
                TimingOptions(timing: $studio.preferences.flow).disabled(studio.working || voice.live)
            }.dashboardBody()
        }
    }
}

struct VoiceServiceSettings: View {
    @ObservedObject var studio: Studio
    @ObservedObject var meter: UsageLog
    @LocalState private var key = ""
    @LocalState private var service: VoiceService = .openAI
    var selected: Bool { studio.preferences.online.enabled && studio.preferences.online.service == service }
    @LocalState private var confirm = false
    @LocalState private var erase = false
    @LocalState private var busy = false
    @LocalState private var note = ""
    @LocalState private var failed = false
    var body: some View {
        SettingsGroup("可选的在线转写") {
            OptionLine("语音服务", service.description) {
                Picker("服务", selection: $service) {
                    ForEach(VoiceService.allCases) { provider in Text(provider.title).tag(provider) }
                }.labelsHidden().frame(width: 192)
            }
            HStack {
                Flag(
                    studio.preferences.online.enabled
                        ? "当前 · " + studio.preferences.online.service.title : "当前 · Apple 语音",
                    studio.preferences.online.enabled ? .sunset : .lagoon)
                Text("各服务使用独立密钥。保存后切换。").guideText(12.5)
            }
            NoteLine("在线转写会将录音发给所选服务商，可能产生费用。连续模式先上传再检查唤醒词，可能包含附近对话。练习始终使用本机语音。", warning: true)
            HStack {
                SecureField("转写专用密钥，留空使用当前服务已保存的密钥", text: $key).inputShell(padding: 8)
                Button("移除密钥") { erase = true }.buttonStyle(PressStyle(.quiet, compact: true))
            }
            OptionLine("每日音频时长上限", "今日预留 \(meter.today.onlineSeconds) 秒。每句按整秒向上取整，单独计算，不计入模型金额上限。") {
                Stepper(
                    "\(studio.preferences.online.minutes) 分钟", value: $studio.preferences.online.minutes, in: 1...480)
            }
            HStack(spacing: 9) {
                if !note.isEmpty {
                    Text(note).font(.system(size: 12.5)).foregroundStyle(failed ? Color.danger : .lagoon).fixedSize(
                        horizontal: false, vertical: true)
                }
                Spacer()
                if studio.preferences.online.enabled {
                    Button("改回系统识别") {
                        studio.preferences.online.enabled = false
                        studio.preferences.allowCloudSpeech = false
                        failed = false
                        note = "已改回 Apple 本机识别。"
                    }.buttonStyle(PressStyle(.outline, compact: true))
                }
                Button(selected ? "更新密钥" : "保存并开启") { confirm = true }
                    .buttonStyle(PressStyle(.tinted, compact: true)).disabled(selected && key.isEmpty)
            }
        }.disabled(busy)
            .onAppear { service = studio.preferences.online.service }
            .onChange(of: service) { _, _ in
                key = ""
                note = ""
                failed = false
            }
            .alert("使用 \(service.title)？", isPresented: $confirm) {
                Button("取消", role: .cancel) {}
                Button("我同意并开启") { update(removing: false) }
            } message: {
                Text(
                    "下一次桌面录音会发给 \(service.endpoint.host ?? "")。\n\(service.description)\n连续模式也可能上传非指令对话。服务按使用量计费，今日上限为 \(studio.preferences.online.minutes) 分钟。"
                )
            }
            .alert("删除 \(service.title) 密钥？", isPresented: $erase) {
                Button("取消", role: .cancel) {}
                Button("移除密钥", role: .destructive) { update(removing: true) }
            } message: {
                Text("只移除所选语音服务的密钥。如果此项已开启，会改回 Apple 本机识别。")
            }
    }
    func update(removing: Bool) {
        let input = key
        let provider = service
        busy = true
        Task {
            defer { busy = false }
            do {
                if removing {
                    try await studio.hub.eraseVoice(provider)
                    if studio.preferences.online.service == provider {
                        studio.preferences.online.enabled = false
                        studio.preferences.allowCloudSpeech = false
                    }
                } else {
                    try await studio.hub.saveVoice(input, service: provider)
                    studio.preferences.online.provider = provider
                    studio.preferences.online.enabled = true
                    studio.preferences.allowCloudSpeech = false
                }
                key = ""
                note = removing ? "已移除所选密钥。" : "已保存，下次桌面语音生效。"
                failed = false
            } catch {
                failed = true
                note = error.localizedDescription
            }
        }
    }
}
