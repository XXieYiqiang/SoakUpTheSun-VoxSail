import MacBridge
import SailCore
import SwiftUI

struct ServiceSettings: View {
    @ObservedObject var studio: Studio
    @ObservedObject var hub: Connections
    @ObservedObject var meter: UsageLog
    @ObservedObject var accounts: Accounts
    @LocalState private var key = ""
    @LocalState private var saving = false
    @LocalState private var removing = false
    @LocalState private var testing = false
    @LocalState private var limits = LivePlannerAPI.operatorSettings()
    private var busy: Bool { studio.working || studio.call.active || saving || hub.checking }
    private var configured: Bool { studio.preferences.model.enabled }
    @LocalState private var live = LiveAPI()
    @LocalState private var second = ""
    @LocalState private var livePreset = 0
    @LocalState private var planPreset = 0
    @LocalState private var workspace = ""
    private var shared: Bool {
        (try? live.scope()) == CloudEndpoint.shared && (try? limits.plannerScope()) == CloudEndpoint.shared
    }
    private var changed: Bool { live != studio.preferences.realtime || limits != studio.preferences.model }
    private var usesOmni: Bool { livePreset == 1 || planPreset == 1 }
    private var endpointHost: String { workspace.trimmed + ".cn-beijing.maas.aliyuncs.com" }
    private func fillWorkspace() {
        if livePreset == 1 { live.address = "https://" + endpointHost + "/api/v1/webrtc/realtime" }
        if planPreset == 1 { limits.base = "https://" + endpointHost + "/compatible-mode/v1" }
    }
    private func chooseLive(_ n: Int) {
        livePreset = n
        if n == 0 { live = LiveAPI() }
        if n == 1 {
            live = LiveAPI(wire: .omni, model: "qwen3.8-omni-flash-realtime")
            fillWorkspace()
        }
    }
    private func choosePlanner(_ n: Int) {
        planPreset = n
        let standard = LivePlannerAPI.operatorSettings()
        if n == 0 {
            limits.api = .responses
            limits.base = standard.base
            limits.model = standard.model
            limits.inputRate = standard.inputRate
            limits.outputRate = standard.outputRate
            limits.tuning = standard.tuning
        } else {
            if n == 1 {
                limits.api = .chat
                limits.model = "qwen3.5-plus"
                fillWorkspace()
            }
            limits.tuning = ModelTuning()
            limits.inputRate = 0
            limits.outputRate = 0
        }
    }
    @ViewBuilder private var selectors: some View {
        OptionLine("实时对话") {
            Picker("双工服务", selection: Binding(get: { livePreset }, set: chooseLive)) {
                Text("OpenAI · GPT-Live").tag(0)
                Text("百炼 · 千问 Omni（实验）").tag(1)
                Text("自定义 WebRTC").tag(2)
            }.labelsHidden().frame(width: 235)
        }
        if livePreset == 2 {
            Picker("实时协议", selection: $live.wire) {
                Text("Live Sessions").tag(LiveAPI.Wire.live)
                Text("Omni Realtime").tag(LiveAPI.Wire.omni)
            }
            TextField("实时接口完整 HTTPS 地址", text: $live.address)
        }
        if livePreset != 0 { TextField("实时模型 ID", text: $live.model) }
        if live.wire == .live {
            OptionLine("开始规划", "委托和首步两项置信度都达到阈值才提前规划。操作仍须通过权限与现场校验。") {
                Stepper("\(live.effectivePlanningPercent)%", value: Binding(
                    get: { live.effectivePlanningPercent }, set: { live.planningPercent = $0 }
                ), in: 50...100, step: 5).frame(width: 120)
            }
        }
        if live.supportsLuna {
            OptionLine("辅助判断", "自动操作时，Live 主动交接与分段判定并行。首步明确即可开始，可能产生额外用量。") {
                Picker("主动交接", selection: Binding(get: { live.usesLuna }, set: { live.useLuna = $0 })) {
                    Text("OpenAI · GPT-6 Luna").tag(true)
                    Text("关闭").tag(false)
                }.labelsHidden().frame(width: 235)
            }
        }
        Divider()
        OptionLine("任务规划") {
            Picker("规划服务", selection: Binding(get: { planPreset }, set: choosePlanner)) {
                Text("OpenAI · GPT-6.1 Terra").tag(0)
                Text("百炼 · 千问").tag(1)
                Text("自定义兼容接口").tag(2)
            }.labelsHidden().frame(width: 235)
        }
        if planPreset == 2 {
            Picker("规划协议", selection: $limits.api) {
                ForEach(ModelAPI.allCases) { Text($0.title).tag($0) }
            }
            TextField("HTTPS 基础地址，含版本路径", text: $limits.base)
        }
        if planPreset != 0 {
            TextField("规划模型 ID，需支持图片和流式输出", text: $limits.model)
            HStack {
                Text("美元 / 百万 token").guideText(12)
                Text("输入")
                TextField("单价", value: $limits.inputRate, format: .number)
                Text("输出")
                TextField("单价", value: $limits.outputRate, format: .number)
            }
        }
        if usesOmni {
            TextField("百炼北京地域 Workspace ID", text: $workspace)
                .onChange(of: workspace) { _, _ in fillWorkspace() }
        }
        if livePreset != 0 { Text(live.address).guideText(12) }
        if planPreset != 0 { Text(limits.base).guideText(12) }
    }
    private var configuration: some View {
        SettingsGroup("模型选择") {
            selectors
            DisclosureGroup("规划速度与连接") {
                SwitchLine("宽屏分区细看", "按画面内容补充最多两张局部图，便于辨认小字，会增加画面用量。", on:$limits.tuning.halves)
                if limits.supportsAdaptiveJPEG {
                    SwitchLine("自动调整整屏清晰度", "小字和密集画面优先保真。连接慢时可压缩文字较大的简单画面，局部图和历史图保持原样。", on:$limits.tuning.adaptiveJPEG)
                }
                if limits.acceptsSocket {
                    SwitchLine("复用规划连接", "同一次通话内并行请求，各任务沿用自己的上下文。", on:$limits.tuning.socket)
                    if limits.tuning.socket {
                        SwitchLine("预先连接规划服务", "建立通话时提前连接，不发送空任务。关闭后在实际请求时连接。", on:Binding(
                            get:{ limits.tuning.warmQuick == true }, set:{ limits.tuning.warmQuick = $0 }))
                    }
                }
                if limits.streaming {
                    OptionLine("无进展时备用请求", "自动模式通常等待 2.5 到 5 秒。长连接发出后一直无响应时，最早约 1.85 秒启用备用。最多补发一次，同一画面可能发送两次，分别计费。") {
                        Picker("备用请求",selection:$limits.tuning.liveBackup) {
                            Text("关闭").tag(ModelTuning.Backup.fixed(0))
                            Text("自动").tag(ModelTuning.Backup.automatic)
                            Text("2.5 秒").tag(ModelTuning.Backup.fixed(2500))
                            Text("5 秒").tag(ModelTuning.Backup.fixed(5000))
                        }.labelsHidden().frame(width:150)
                    }
                }
                if limits.officialAPI && limits.api == .responses {
                    SwitchLine("Fast 服务", "仅适用于支持 Fast 的模型。按所填标准单价的两倍估算预算，实际计费以服务商为准。", on:$limits.tuning.priority)
                    OptionLine("需要深入规划时") {
                        Picker("思考强度",selection:$limits.tuning.first) {
                            ForEach(ThinkingLevel.allCases) { Text($0.name).tag($0) }
                        }.labelsHidden().frame(width:150)
                    }
                }
            }
            Divider()
            SecureField(shared ? "OpenAI API 密钥（所选模型共用）" : "实时对话密钥", text: $key)
            if !shared { SecureField("任务规划密钥", text: $second) }
            Text("密钥保存在本机钥匙串。通话时麦克风和所选屏幕会共享给实时服务，规划服务可收到指令、截图、窗口文字和操作结果。").guideText(12)
            HStack {
                if configured && !changed { Button("移除密钥", role: .destructive) { removing = true } }
                Spacer()
                if hub.checking {
                    Button("取消测试") { hub.cancelTest() }
                } else {
                    Button("测试规划 API") { testing = true }.disabled(
                        !configured || changed || busy || !key.isEmpty || !second.isEmpty)
                }
                Button("返回对话") { studio.open(.live) }.buttonStyle(PressStyle(.tinted, compact: true))
                Button(changed ? "保存配置" : "保存密钥") { save(remove: false) }
                    .buttonStyle(PressStyle(.strong, compact: true)).disabled(busy)
            }
            if !hub.feedback.isEmpty { NoteLine(hub.feedback, warning: hub.problem) }
        }.disabled(saving || studio.call.active || studio.working)
            .onChange(of: live.address) { _, _ in key = "" }
            .onChange(of: live.wire) { _, _ in key = "" }
            .onChange(of: limits.base) { _, _ in
                second = ""
                if !limits.acceptsSocket { limits.tuning.socket = false; limits.tuning.priority = false }
            }
            .onChange(of: limits.api) { _, _ in
                second = ""
                if !limits.acceptsSocket { limits.tuning.socket = false; limits.tuning.priority = false }
            }
            .onChange(of: shared) { _, _ in
                key = ""
                second = ""
            }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageTitle("模型与用量", "可以单独更换实时对话和任务规划服务。") {
                    Flag(changed ? "尚未保存" : configured ? "已保存密钥" : "待配置", configured ? .lagoon : .sunset)
                }
                configuration
                SettingsGroup("今日用量") {
                    OptionLine("实时通话", "规划预算不含通话和辅助判断，费用以服务商账单为准。") {
                        Text("\(meter.today.liveSeconds / 60) 分 \(meter.today.liveSeconds % 60) 秒")
                    }
                    OptionLine(
                        "规划请求",
                        "输入 \(meter.today.input) · 输出 \(meter.today.output) token · 含 \(meter.today.unconfirmed) 次未结算预留"
                    ) {
                        Text("\(meter.today.calls) 次 · 约 $\(meter.today.amount,specifier:"%.3f")")
                    }
                    Divider()
                    OptionLine("每日规划请求上限", "包括任务判断、预判和连接测试。") {
                        Stepper("\(limits.dailyLimit) 次", value: $limits.dailyLimit, in: 1...2000)
                    }
                    OptionLine("每日规划预算（美元）", "0 表示不限金额。此限制不包括实时通话。") {
                        TextField("0", value: $limits.allowance, format: .number).frame(width: 105)
                    }
                    OptionLine("累计规划预算（美元）", "按输入、输出及缓存单价估算。") {
                        TextField("0", value: $limits.totalLimit, format: .number).frame(width: 105)
                    }
                    OptionLine("限制单个任务的规划请求", "关闭时，单个任务不限请求次数。每日上限和预算仍然生效。") {
                        if studio.preferences.limitsTaskRequests {
                            Stepper("\(studio.preferences.requests) 次", value: $studio.preferences.requests, in: 1...60)
                        }
                        Toggle("限制单个任务的规划请求", isOn: $studio.preferences.limitsTaskRequests)
                            .labelsHidden().toggleStyle(.switch)
                    }
                    OptionLine("网页搜索") {
                        Picker("服务", selection: $studio.preferences.searchProvider) {
                            ForEach(BrowserSearch.Provider.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.labelsHidden().frame(width: 170)
                    }
                    HStack {
                        Spacer()
                        Button("保存上限") {
                            var options = studio.preferences.model
                            options.dailyLimit = limits.dailyLimit
                            options.allowance = limits.allowance
                            options.totalLimit = limits.totalLimit
                            guard (try? options.validate(key: "check")) != nil else {
                                hub.report("请检查单价和预算。", error: true)
                                return
                            }
                            studio.preferences.model = options
                            hub.report("已保存规划上限。")
                        }.disabled(
                            !(0...1_000_000).contains(limits.allowance) || !(0...1_000_000).contains(limits.totalLimit))
                    }
                }.disabled(busy)
            }.dashboardBody()
        }.onAppear {
            limits = studio.preferences.model
            live = studio.preferences.realtime
            let suffix = ".cn-beijing.maas.aliyuncs.com"
            let host = (try? live.endpoint().host) ?? ""
            let planHost = (try? limits.endpoint().host) ?? ""
            let selected = host.hasSuffix(suffix) ? host : planHost
            if selected.hasSuffix(suffix) { workspace = String(selected.dropLast(suffix.count)) }
            livePreset = live.supportsLuna && live.model == LiveSession.model ? 0 : 2
            if live.wire == .omni && live.address == "https://" + endpointHost + "/api/v1/webrtc/realtime" {
                livePreset = 1
            }
            planPreset = limits.officialAPI && limits.model == LivePlannerAPI.model && limits.api == .responses ? 0 : 2
            if limits.api == .chat && limits.base == "https://" + endpointHost + "/compatible-mode/v1" {
                planPreset = 1
            }
            meter.refresh()
        }
        .onDisappear {
            key = ""
            second = ""
        }
        .alert("移除当前已保存的对话和规划密钥？", isPresented: $removing) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { save(remove: true) }
        }.alert("向已保存的规划 API 发送固定测试文字？", isPresented: $testing) {
            Button("取消", role: .cancel) {}
            Button("测试") { hub.test(studio.preferences.model, key: key) }
        } message: {
            Text("会产生 API 用量。不会开启麦克风或采集屏幕。")
        }
    }
    private func save(remove: Bool) {
        guard !busy else { return }
        saving = true
        let input = key
        let other = second
        var plan = limits
        plan.enabled = true
        let selected = live
        Task {
            defer { saving = false }
            do {
                if remove {
                    try await hub.removeKeys(studio.preferences.realtime, planner: studio.preferences.model)
                } else {
                    if usesOmni
                        && (workspace.isEmpty
                            || !workspace.utf8.allSatisfy({
                                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
                            }))
                    {
                        throw SailError("请填写百炼业务空间 ID。")
                    }
                    try await hub.saveAPIs(selected, planner: plan, liveKey: input, planKey: other)
                }
                second = ""
                key = ""
                var settings = studio.preferences
                if !remove {
                    settings.model = plan
                    settings.realtimeAPI = selected
                }
                settings.model.enabled = !remove
                limits = settings.model
                if remove { live = settings.realtime }
                settings.unifiedAPI = true
                settings.preferPlanner = !remove
                studio.preferences = settings
                hub.report(remove ? "已移除密钥。" : "已保存。开始对话时会连接实时 API。")
            } catch { hub.report(error.localizedDescription, error: true) }
        }
    }
}
