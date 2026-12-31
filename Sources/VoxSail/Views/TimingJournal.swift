import AppKit
import SailCore
import SwiftUI

/// No views in the normal command path observe the event stream.
struct TimingJournal: View {
    let studio: Studio
    @ObservedObject var archive: LatencyArchive
    @LocalState private var expanded = false
    @LocalState private var filter: Scope = .all
    @LocalState private var focus: UUID?
    @LocalState private var requestFocus: UUID?
    @LocalState private var limit = 12
    @LocalState private var clearing = false
    @LocalState private var pending: LatencyRetention?
    @LocalState private var exportResult = ""
    @LocalState private var exporting = false

    private enum Scope: String, CaseIterable {
        case all = "全部", exceptions = "需留意", speech = "语音", model = "模型", desktop = "操作"
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: 12) {
                    retentionRow
                    if !archive.warning.isEmpty { Text(archive.warning).foregroundStyle(Color.sunset) }
                    if archive.loading { Text("正在读取诊断记录…").guideText() }
                    if archive.retention != .disabled {
                        details(archive.snapshot())
                    } else {
                        Text("已关闭时延诊断。").guideText()
                    }
                    if !exportResult.isEmpty { Text(exportResult).guideText() }
                }.padding(.top, 14).padding(.leading, 6)
            }
        } label: {
            HStack {
                Label("时延诊断", systemImage: "waveform.path.ecg").font(.system(size: 14, weight: .medium))
                Spacer()
                Text(archive.retention.label + " · \(archive.count) 条").guideText(12)
            }
        }.padding(.horizontal, 18).padding(.vertical, 15).card(corner: 14)
        .alert("清空时延诊断？", isPresented: $clearing) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) { archive.purge(); resetFilters() }
        } message: {
            Text("删除内存和本机文件中的时延明细。会话记录、用量和已导出的文件将保留。")
        }
        .alert("切换记录方式并清空现有诊断？", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { choice in
            Button("取消", role: .cancel) { pending = nil }
            Button("切换并清空", role: .destructive) { apply(choice) }
        } message: { choice in Text("将清空当前诊断记录。之后采用「\(choice.label)」。") }
    }

    private var retentionRow: some View {
        HStack(spacing: 12) {
            Text("诊断仅记录时间、随机编号、步骤类型、耗时和状态。不会记录指令、画面、录音或密钥。")
                .guideText(12).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Picker("保留时间", selection: Binding(
                get: { archive.retention },
                set: { choice in
                    guard choice != archive.retention else { return }
                    if archive.count > 0 || archive.loading || archive.retention.savesToDisk { pending = choice }
                    else { apply(choice) }
                }
            )) {
                ForEach(LatencyRetention.allCases, id: \.rawValue) { value in
                    Text(value.label).tag(value)
                }
            }.labelsHidden().accessibilityLabel("诊断保留时间").frame(width: 180)
        }
    }

    @ViewBuilder private func details(_ all: [LatencySample]) -> some View {
        let taskRows = focus.map { LatencySample.forTask($0, in: all) } ?? all
        let scoped = requestFocus.map { id in taskRows.filter { $0.request == id } } ?? taskRows
        let visible = filter == .all ? scoped : scoped.filter(matches)
        let stats = LatencySummary.recent(scoped)
        if all.isEmpty {
            Text("下一次说话或执行指令后，这里会显示各环节耗时。").guideText(12)
        } else {
            if !stats.isEmpty { summary(stats) }
            HStack {
                Picker("事件分类", selection: $filter) {
                    ForEach(Scope.allCases, id: \.rawValue) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 340)
                Spacer()
                Button("导出明细") { save(visible) }
                    .buttonStyle(PressStyle(.tinted, compact: true))
                    .disabled(visible.isEmpty || exporting)
                    .help("导出当前筛选范围内的全部明细，格式为 JSON Lines")
                Button("清空") { clearing = true }.buttonStyle(PressStyle(.outline, compact: true))
            }
            if let focus {
                Button("任务 \(focus.shortLabel) · 返回全部任务") { resetFilters() }
                    .buttonStyle(.plain).foregroundStyle(Color.tide)
            }
            if let requestFocus {
                Button("请求 \(requestFocus.shortLabel) · 返回全部请求") {
                    self.requestFocus = nil
                    limit = 24
                }.buttonStyle(.plain).foregroundStyle(Color.tide)
            }
            if filter == .model || requestFocus != nil {
                Text("首事件和首段内容从发出请求起算，各阶段可能重叠。心跳仅反映通道往返。等待首包包含网络和服务端耗时，服务端未报告时无法单独拆分。").guideText()
            }
            if visible.isEmpty {
                Text("当前筛选下没有事件。").guideText()
            }
            ForEach(Array(visible.suffix(limit).reversed())) { row in
                Divider()
                entry(row)
            }
            if visible.count > limit {
                Button("显示更早的记录") { limit += 24 }.buttonStyle(.plain).foregroundStyle(Color.tide)
            }
            Text("声音到首字为估算。交接到首动作含人工确认，首个预览或回复含网络与服务处理。各阶段可能并行，耗时不可直接相加。")
                .guideText(12).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func summary(_ stats: [LatencySummary]) -> some View {
        DisclosureGroup("最近 1,000 条事件中的成功耗时") {
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
                GridRow {
                    Text("阶段")
                    Text("样本")
                    Text("中位数")
                    Text("P95")
                }.foregroundStyle(Color.subtle)
                ForEach(stats) { item in
                    GridRow {
                        Text(item.id.label)
                        Text("\(item.count)")
                        Text("\(item.median) ms")
                        Text("\(item.p95) ms")
                    }
                }
            }.monospacedDigit().padding(.top, 7)
        }.font(.system(size: 12.5))
    }

    private func entry(_ row: LatencySample) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Text(row.time, format: .dateTime.month().day().hour().minute().second().secondFraction(.fractional(3)))
                    .monospacedDigit().foregroundStyle(Color.subtle)
                Text(row.stage.label).fontWeight(.medium)
                if let n = row.evidenceCount { Text("\(n) 项").foregroundStyle(Color.subtle) }
                if let kind = row.kind { Text(kind.label(for:row.stage)).foregroundStyle(Color.subtle) }
                Spacer()
                Text(outcomeLabel(row)).foregroundStyle(row.outcome.needsAttention ? Color.sunset : Color.bodyInk)
                if let ms = row.milliseconds { Text("\(ms) ms").monospacedDigit().fontWeight(.medium) }
            }
            HStack(spacing: 12) {
                if let task = row.task {
                    Button("任务 \(task.shortLabel)") { focus = task; requestFocus = nil; filter = .all; limit = 24 }
                        .buttonStyle(.plain).foregroundStyle(Color.tide).help("只看此任务及关联语音")
                }
                if let id = row.turn, row.request == nil { Text("语音 \(id.shortLabel)") }
                if let id = row.request {
                    if row.stage.belongsToCall {
                        Text("通话 " + id.shortLabel)
                    } else {
                        Button("请求 " + id.shortLabel) { requestFocus = id; filter = .all; limit = 24 }
                            .buttonStyle(.plain).foregroundStyle(Color.tide).help("只看这一次请求的各阶段")
                    }
                }
                if let rev = row.speechRevision { Text("语音版本 \(rev)") }
                if let span = row.span {
                    Text("原始 \(span.source) · 当前 \(span.draft) · 交接 \(span.admitted) 字")
                    if let n = span.eventRevision { Text("判定版本 \(n)") }
                }
                if let link = row.connection { Text("连接 \(link.shortLabel)") }
                if let step = row.step, step > 0 { Text("步骤 \(step)") }
                if let code = row.status { Text(row.kind == .socket ? "状态 \(code)" : "HTTP \(code)") }
            }.font(.system(size: 11.5)).foregroundStyle(Color.subtle)
        }.font(.system(size: 12.5)).textSelection(.enabled)
    }

    private func outcomeLabel(_ row:LatencySample) -> String {
        guard row.stage == .backupSkipped else { return row.outcome.label }
        switch row.outcome {
        case .superseded: return "语音或任务已变化"
        case .skipped: return "当前规划不适用备用"
        case .blocked: return "并发、设置或用量限制"
        case .ignored: return "主请求已有输出或尚未发出"
        case .rejected: return "未能预留请求"
        case .unverified: return "页面或焦点已变化"
        default: return row.outcome.label
        }
    }

    private func matches(_ row: LatencySample) -> Bool {
        if filter == .exceptions {
            return row.outcome.needsAttention || [.fallback, .retry, .backup, .callRecovery, .deviceRecovery].contains(row.stage)
        }
        switch row.stage {
        case .socketCreated, .socketJoined, .socketReused, .handshakeWait, .writeToEvent,
             .packetBuild, .socketOpen, .socketRTT, .socketWrite, .httpReused, .requestDNS, .requestConnect, .requestTLS, .requestUpload, .requestWait,
             .reportedServer, .firstEvent, .firstGenerated, .eventToContent, .contentToStep, .noContent,
             .waitingForEvent, .waitingForStep, .backupArmed, .backupSkipped, .backupWon, .revisionBatch, .focusReused, .entryRetained, .goalReduced: return filter == .model
        case .requestQueue, .requestBuild, .socketRotation, .requestStart, .firstResponse, .firstStep, .requestEnd,
             .fallback, .retry, .backup: return filter == .model
        case .metricVisualReady, .metricReranked, .metricRetained, .metricStale, .metricReplaced,
             .metricIncomplete, .metricAmbiguous, .metricPrecision, .metricParallel, .metricRecheck, .metricRefresh, .metricRegion, .metricUnit, .metricClipped,
             .scopePrevented, .evidenceRead, .evidenceKept, .targetRebound, .methodExhausted,
             .scrollReceiver, .scrollOffset, .scrollContent, .scrollRecheck,
             .inputVerified, .resultChecked, .scrollProgress, .annotationMounted,
             .run, .planning, .observation, .preflight, .dispatch, .settling, .replayBlocked: return filter == .desktop
        default: return filter == .speech
        }
    }

    private func apply(_ choice: LatencyRetention) {
        studio.preferences.diagnosticRetention = choice
        pending = nil
        resetFilters()
    }

    private func resetFilters() {
        focus = nil
        requestFocus = nil
        limit = 12
        filter = .all
        exportResult = ""
    }

    private func save(_ records: [LatencySample]) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "VoxSail-timing.jsonl"
        panel.title = "导出当前筛选下的 \(records.count) 条时延记录"
        exporting = true
        panel.begin { result in
            guard result == .OK, let url = panel.url else { exporting = false; return }
            Task { @MainActor in
                defer { exporting = false }
                do {
                    try await Task.detached(priority: .utility) {
                        try LatencySample.export(records).write(to: url, options: .atomic)
                    }.value
                    exportResult = "已导出 \(records.count) 条记录。导出的副本由你保管，不会自动清理。"
                } catch { exportResult = "导出失败，请换一个可写的位置。" }
            }
        }
    }
}

private extension UUID {
    var shortLabel: String { String(uuidString.prefix(8)) }
}

private extension LatencyRetention {
    var label: String {
        switch self {
        case .disabled: "关闭"
        case .session: "仅本次运行"
        case .threeDays: "本机 3 天 · 5 MB"
        }
    }
}

private extension LatencyStage {
    var label: String {
        switch self {
        case .callLink: "准备及连接通话"
        case .callPreparation: "检查权限、设备和接口配置"
        case .callPermissions: "检查权限和输入设备"
        case .callCredentials: "读取通话凭据"
        case .microphoneStart: "通话就绪后启动麦克风"
        case .mediaPath: "媒体传输方式"
        case .liveOffer: "准备本机媒体通道"
        case .liveAnswer: "等待实时服务应答"
        case .rtcRoute: "选择媒体线路（ICE）"
        case .rtcHandshake: "建立加密连接（DTLS）"
        case .rtcEvents: "打开事件通道"
        case .rtcSession: "等待会话开始信号"
        case .callRecovery: "恢复实时连接"
        case .deviceRecovery: "恢复麦克风"
        case .callEnd: "通话全程（含准备）"
        case .turnStart: "语音轮次开始"
        case .onsetToText: "声音到首字（估算）"
        case .captureQueue: "采集排队峰值"
        case .mediaQueue: "媒体缓冲峰值"
        case .audioBridge: "本机音频提交"
        case .decision: "双工判断"
        case .decisionQueue: "其中判断排队"
        case .handoff: "静音到交接"
        case .earlyHandoff: "提前交接"
        case .routing: "任务关联"
        case .turnLinked: "语音已关联任务"
        case .speechJoined: "语音并入进行中的指令"
        case .speechHold: "等待后续语音，保留任务进度"
        case .speechResumed: "新要求已接上原任务"
        case .speechPause: "已确认语音暂停"
        case .speechRenewed: "动作下发后再次发声"
        case .lateSpeech: "迟到的语音已归入原任务"
        case .forecastLead: "交接前已开始视觉规划"
        case .forecastReady: "取用提前规划结果"
        case .forecastJoined: "接续提前规划的等待时间"
        case .forecastDeclined: "未采用提前规划"
        case .openingKept: "补充语音时保留首步"
        case .revisionViewChanged: "补充语音后画面变化，重新规划"
        case .scopePrevented: "操作超出当前范围"
        case .evidenceRead: "读取可见候选"
        case .evidenceKept: "复用同帧候选"
        case .targetRebound: "按对象重新定位"
        case .methodExhausted: "相同证据下停止重复尝试"
        case .submissionCheck: "提交目标核对"
        case .submissionReview: "提交结果复查"
        case .localSpeechHint: "本机语音准备"
        case .framePreparation: "提前编码"
        case .framePreparedHit: "复用提前编码"
        case .labelReuse: "复用画面识别"
        case .inputVerified: "动作效果核对"
        case .resultChecked: "任务交付核对"
        case .scrollProgress: "列表位置核对"
        case .scrollReceiver: "滚动区域核对"
        case .scrollOffset: "滚动条位移"
        case .scrollContent: "内容位移"
        case .scrollRecheck: "延迟位移复核"
        case .waitingForEvent: "超时前未收到事件"
        case .waitingForStep: "已收到事件，未取得可用步骤"
        case .annotationMounted: "标注已挂载"
        case .annotationPlaced: "图形已交给标注层"
        case .textToHandoff: "首段文字到交接"
        case .onsetToAction: "声音到首次派发（旧记录含准备）"
        case .firstVisibleEffect: "声音到首个可核实效果"
        case .dispatchReceipt: "实际派发回执"
        case .scrollRetarget: "滚动区域重定位"
        case .scrollAdjusted: "按语音校正滚动方向或幅度"
        case .planJoined: "沿用在途规划"
        case .tailProtected: "保留未完成尾句"
        case .revisionRecaptured: "跳过旧图，按新画面规划"
        case .revisionTargetKept: "目标区域未变，沿用补充规划"
        case .handoffToPlan: "交接到规划"
        case .handoffToCheck: "交接到核对"
        case .handoffToAction: "交接到首次派发（旧记录含准备）"
        case .userWait: "等待用户"
        case .turnEnd: "语音轮次收尾"
        case .requestQueue: "请求排队"
        case .requestBuild: "准备请求"
        case .socketRotation: "切换规划连接"
        case .requestStart: "请求发出"
        case .packetBuild: "准备画面与上下文"
        case .speechSpan: "语音片段与交接范围"
        case .speechRollback: "语音草稿发生回退"
        case .speechGap: "暂存片段，等待连续判定"
        case .speechRecovered: "完整判定已覆盖暂存片段"
        case .speechVerdictIgnored: "未采用旧版本判定"
        case .socketCreated: "创建规划连接"
        case .socketJoined: "使用正在握手的连接"
        case .socketReused: "使用已连通的连接"
        case .handshakeWait: "发送开始后剩余握手时间"
        case .writeToEvent: "写入完成到首事件（网络与服务合计）"
        case .metricVisualReady: "视觉标注已就绪，直接复核原画面"
        case .metricReranked: "同一批候选，已在本机重新排名"
        case .metricRetained: "指标和目标未变，沿用已核对的位置"
        case .metricStale: "排名证据已变化，旧标注未发出"
        case .metricReplaced: "可辨认的比较对象已全部更换"
        case .metricIncomplete: "可比较的候选不足"
        case .metricAmbiguous: "指标归属、单位或覆盖不确定"
        case .metricPrecision: "排名或数值精度不确定"
        case .metricParallel: "读数与视觉准备并行"
        case .metricRefresh: "候选仍在加载，已更新规划画面"
        case .metricRegion: "仅重读变化行并重算排名"
        case .metricUnit: "数值单位不一致"
        case .metricClipped: "候选贴近截屏边缘，需核对完整性"
        case .metricRecheck: "重新核对候选与排名"
        case .socketOpen: "规划 WebSocket 握手完成（可能与发送重叠）"
        case .socketRTT: "通道心跳往返（参考）"
        case .socketWrite: "通道发送完成"
        case .requestDNS: "DNS 解析"
        case .requestConnect: "连接建立（含 TLS）"
        case .httpReused: "复用了 HTTP 连接"
        case .requestTLS: "TLS 握手"
        case .requestUpload: "HTTP 请求发送"
        case .requestWait: "发送结束至响应头（含网络）"
        case .reportedServer: "服务端自报处理"
        case .firstEvent: "发出至首个事件"
        case .firstGenerated: "发出至首段内容"
        case .eventToContent: "首事件至首段内容"
        case .contentToStep: "首段内容至可用步骤"
        case .noContent: "结束前未收到内容"
        case .backupArmed: "备用触发阈值"
        case .backupSkipped: "备用未启动"
        case .backupWon: "备用结果被采用"
        case .revisionBatch: "合并语音增量"
        case .focusReused: "复用已定位的输入框"
        case .entryRetained: "按原输入回执核对"
        case .goalReduced: "精简当前规划目标"
        case .firstResponse: "首个预览或回复"
        case .firstStep: "首个可用步骤"
        case .requestEnd: "请求全程"
        case .fallback: "切换传输方式"
        case .retry: "重试请求"
        case .backup: "启用备用请求"
        case .run: "任务"
        case .planning: "规划"
        case .observation: "获取画面"
        case .preflight: "动作前核对"
        case .dispatch: "下发动作"
        case .settling: "等待画面稳定"
        case .replayBlocked: "防重复拦截"
        }
    }
}

private extension LatencyKind {
    func label(for stage: LatencyStage) -> String {
        if (stage == .decision || stage == .decisionQueue), self == .native || self == .assisted {
            return VoiceLog.Decision.routeLabel(viaTranscript:self == .assisted)
        }
        return label
    }

    var label: String {
        switch self {
        case .direct: "直接关联"
        case .assisted: "辅助"
        case .native: "原生"
        case .webKit: "WebKit"
        case .http: "HTTP"
        case .socket: "WebSocket"
        case .visual: "视觉"
        case .text: "文字"
        case .click: "点击"
        case .type: "输入"
        case .key: "按键"
        case .scroll: "滚动"
        case .launch: "打开应用"
        case .drag: "拖动"
        case .pointer: "指针"
        case .annotation: "标注"
        case .observe: "观察"
        case .wait: "等待"
        case .clarification: "补充信息"
        case .approval: "操作确认"
        case .guidance: "等候用户操作"
        case .other: "其他"
        }
    }
}

private extension LatencyOutcome {
    var label: String {
        switch self {
        case .ok: "完成"
        case .started: "开始"
        case .cancelled: "已取消"
        case .failed: "失败"
        case .timeout: "超时"
        case .blocked: "已拦截"
        case .unchanged: "无变化"
        case .paused: "暂停"
        case .skipped: "跳过"
        case .superseded: "已更新"
        case .network: "网络异常"
        case .rejected: "请求被拒"
        case .socketLimit: "规划连接已达上限"
        case .invalid: "数据无效"
        case .ignored: "已忽略"
        case .repeated: "重复"
        case .uncertain: "待核实"
        case .unrecognized: "缺少识别或交接记录"
        case .notRouted: "已判定，未交接"
        case .incompleteSpeech: "首步尚不明确"
        case .noSpeechDecision: "已有听写，未收到判定"
        case .missingApp: "应用未找到"
        case .missingWindow: "已离开前台窗口"
        case .covered: "目标被遮挡"
        case .outside: "目标在窗口外"
        case .unverified: "落点无法核实"
        case .backupOff: "备用已关闭"
        case .budgetLimit: "请求额度不足"
        case .busy: "其他规划仍在运行"
        case .recovering: "正在重试或更换方案"
        case .provisional: "预规划或等待确认"
        case .verifiedControl: "已核对控件"
        case .inProgress: "主请求正在生成"
        case .unsent: "主请求尚未发出"
        case .manualInput: "用户正在操作键鼠"
        case .inputUnavailable: "输入权限、安全状态或显示器变化"
        case .paneChanged: "滚动区域变化"
        case .paneBoundary: "已到滚动边界"
        case .pageChanged: "接收窗口或页面变化"
        case .opposite: "位移方向相反"
        }
    }
}
