import SailCore
import SwiftUI

struct Journal: View {
    @ObservedObject var studio: Studio
    @LocalState private var confirmClear = false
    @LocalState private var filter = 0
    @LocalState private var search = ""
    var filtered: [Trip] {
        studio.trips.filter { trip in
            if filter == 1 && trip.rehearsal || filter == 2 && !trip.rehearsal { return false }
            return search.trimmed.isEmpty || trip.goal.localizedCaseInsensitiveContains(search)
                || trip.result.localizedCaseInsensitiveContains(search)
                || trip.title.localizedCaseInsensitiveContains(search)
        }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 19) {
                PageTitle("会话记录", "任务详情在退出后清空。本机诊断与任务统计可分别管理。") {
                    Button {
                        confirmClear = true
                    } label: {
                        Label("清空记录", systemImage: "trash")
                    }
                    .buttonStyle(PressStyle(.outline, compact: true)).disabled((studio.trips.isEmpty && studio.voiceLog.rows.isEmpty) || studio.working)
                }
                if studio.call.operating && studio.call.active {
                    DuplexDock(studio: studio, call: studio.call, nav: studio.nav).card(corner: 15)
                }
                TimingJournal(studio: studio, archive: studio.diagnostics)
                LocalReports(studio: studio, archive: studio.reports)
                if !studio.voiceLog.rows.isEmpty {
                    DisclosureGroup("实时语音过程 · 最近 \(studio.voiceLog.rows.count) 轮") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("声音到首字按麦克风音量估算，包含本机缓冲、传输和识别。双工判断从收到听写到收到分类结果。首个动作耗时包含等待确认。仅在本次运行中保留。")
                                .guideText(12)
                            ForEach(studio.voiceLog.rows) { row in
                                Divider()
                                HStack {
                                    Text(row.time, format: Date.FormatStyle().hour().minute().second())
                                        .monospacedDigit().guideText(12)
                                    Text(row.statusLabel).rowTitle()
                                    Spacer()
                                }
                                if !row.summary.isEmpty { Text(row.summary).guideText(12.5) }
                            }
                        }.padding(.top, 8)
                    }.padding(15).card(corner: 12)
                }
                if studio.trips.isEmpty {
                    VStack(spacing: 16) {
                        PracticeSketch().scaleEffect(1.45).padding(30)
                        Text("还没有已结束的任务").font(.system(size: 18, weight: .medium))
                        Text("每次操作完成后，可以在这里检查动作顺序、结果与耗时。").guideText()
                        Button("开始实时对话") { studio.open(.live) }.buttonStyle(PressStyle(.tinted)).padding(.top, 5)
                    }.frame(maxWidth: .infinity, minHeight: 420)
                } else {
                    HStack(spacing: 13) {
                        Picker("范围", selection: $filter) {
                            Text("全部").tag(0)
                            Text("桌面").tag(1)
                            Text("练习").tag(2)
                        }.pickerStyle(.segmented).labelsHidden().frame(width: 200)
                        Spacer()
                        HStack(spacing: 7) {
                            Image(systemName: "magnifyingglass").foregroundStyle(Color.subtle)
                            TextField("搜索会话", text: $search).textFieldStyle(.plain)
                            if !search.isEmpty {
                                CircleButton(symbol: "xmark", title: "清除搜索", size: 20) { search = "" }
                            }
                        }.padding(.horizontal, 11).frame(width: 207, height: 33).card(corner: 10)
                    }
                    if filtered.isEmpty {
                        Text("没有匹配的记录").guideText().padding(.vertical, 40).frame(maxWidth: .infinity)
                    }
                    ForEach(filtered) { trip in
                        TripView(trip: trip, selected: studio.selectedTrip == trip.id) {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                studio.selectedTrip = studio.selectedTrip == trip.id ? nil : trip.id
                            }
                        } reuse: {
                            studio.draft = trip.goal
                            studio.open(.live)
                        }
                    }
                }
            }.dashboardBody()
        }.alert("清空本次会话记录？", isPresented: $confirmClear) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) { studio.clearRecords() }
        } message: {
            Text("将删除本次语音过程、任务、缩略图和标注，并重置练习手记。时延诊断和本机统计各有清空按钮。模型费用记录和系统钥匙串不受影响。")
        }
    }
}
struct TripView: View {
    let trip: Trip
    let selected: Bool
    var toggle: () -> Void
    var reuse: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 12) {
                    PalletIcon(trip.rehearsal ? "book.closed" : "display", trip.rehearsal ? .lagoon : .tide, size: 39)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(trip.title).font(.system(size: 14.5, weight: .medium)).lineLimit(1)
                        HStack(spacing: 7) {
                            Text(trip.started, format: Date.FormatStyle().hour().minute().second())
                            Text("·")
                            Text(trip.rehearsal ? "练习" : trip.mode.title)
                            Text("·")
                            Text(trip.rehearsal || trip.mode != .automatic ? "\(trip.steps.count) 步" : trip.deliverySummary)
                            Text("·")
                            Text(String(format: "%.1f 秒", trip.duration))
                            if trip.requests > 0 { Text("·   \(trip.requests) 次请求") }
                        }.font(.system(size: 12)).foregroundStyle(Color.subtle)
                    }
                    Spacer()
                    Flag(trip.deliveryStatus, trip.phase.tint)
                    Image(systemName: "chevron.down").rotationEffect(.degrees(selected ? 180 : 0)).foregroundStyle(
                        Color.subtle)
                }.padding(.horizontal, 18).padding(.vertical, 16).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if selected {
                VStack(alignment: .leading, spacing: 14) {
                    Divider()
                    Text(trip.goal).font(.system(size: 14)).foregroundStyle(Color.bodyInk).textSelection(.enabled)
                        .lineSpacing(3)
                    if !trip.steps.isEmpty {
                        VStack(alignment: .leading, spacing: 15) {
                            ForEach(trip.steps) { step in
                                HStack(alignment: .top, spacing: 12) {
                                    Image(systemName: step.symbol).foregroundStyle(Color.tide).frame(width: 20)
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 8) {
                                            Text(step.label).font(.system(size: 13.5, weight: .medium))
                                                .textSelection(.enabled)
                                            if step.beforeQuiet {
                                                Text("停顿前发出").font(.system(size: 11.5, weight: .medium))
                                                    .foregroundStyle(Color.lagoon).fixedSize()
                                                    .help("这一步发出时还没收到本轮语音结束信号。停顿检测可能比实际说完晚一些。")
                                            }
                                            if step.streamed {
                                                Text("流式执行").font(.system(size: 11.5, weight: .medium))
                                                    .foregroundStyle(Color.lagoon).fixedSize()
                                                    .help("这一步已单独核对并发出，当时整份方案还没有核对完。")
                                            }
                                        }
                                        if !step.detail.isEmpty {
                                            Text(step.detail).guideText(12.5).textSelection(.enabled)
                                        }
                                    }
                                    Spacer()
                                    Text(String(format: "+ %.2f s", step.time.timeIntervalSince(trip.started)))
                                        .monospacedDigit().foregroundStyle(Color.subtle).font(.system(size: 11.5))
                                }
                            }
                        }.padding(15).background(Color.tray, in: RoundedRectangle(cornerRadius: 11))
                    }
                    if let blocked = trip.blockedClick, !trip.result.contains(blocked.rawValue) {
                        Text("未发出点击 · " + blocked.rawValue).guideText(12.5).textSelection(.enabled)
                    }
                    if !trip.planningEvents.isEmpty {
                        DisclosureGroup("规划记录（工具返回后仍需执行）") {
                            Text(trip.planningEvents.joined(separator:"\n"))
                                .guideText(12.5).textSelection(.enabled)
                                .frame(maxWidth:.infinity, alignment:.leading)
                        }
                    }
                    Text(trip.result).lineSpacing(4).textSelection(.enabled).foregroundStyle(Color.bodyInk)
                    Button("填回指令框", action: reuse).buttonStyle(PressStyle(.tinted, compact: true))
                }.padding(.horizontal, 18).padding(.bottom, 17)
            }
        }.card()
    }
}
