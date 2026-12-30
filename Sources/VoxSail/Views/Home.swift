import MacBridge
import SailCore
import SwiftUI

struct PracticeSketch: View {
    var body: some View {
        ZStack {
            Circle().fill(Color(0xA2CEFD).opacity(0.49)).frame(width: 74, height: 74)
            RoundedRectangle(cornerRadius: 7).fill(Color(0x739DF7)).frame(width: 66, height: 46)
                .rotationEffect(.degrees(-12)).offset(x: -6, y: -2)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 2.5) {
                    ForEach([0xFF9292, 0xF5C760, 0x66D2B5], id: \.self) { c in
                        Circle().fill(Color(UInt32(c))).frame(width: 3.5, height: 3.5)
                    }
                }
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 3).fill(Color(0xE2EBFF)).frame(width: 15, height: 26)
                    VStack(spacing: 4) {
                        ForEach(0..<3) { n in
                            Capsule().fill(Color(n == 0 ? 0x7AB7FE : 0xDBE7F6)).frame(width: 31, height: 4.5)
                        }
                    }
                }
            }.padding(7).background(.white, in: RoundedRectangle(cornerRadius: 7)).rotationEffect(.degrees(7)).offset(
                x: 5, y: 2)
            Image(systemName: "cursorarrow").font(.system(size: 22, weight: .bold)).foregroundStyle(Color(0x2A54C7))
                .shadow(color: .white, radius: 1).offset(x: 28, y: 20)
        }.accessibilityHidden(true)
    }
}

struct CommandBox: View {
    @ObservedObject var studio: Studio
    @ObservedObject var voice: VoiceInput
    var floating = false
    var short = false
    private var submitLabel: String {
        if let task = studio.typedReturn { return (task.readOnly ? "核对 " : "切回 ") + String(task.number) }
        if TaskReference.parse(studio.draft) != nil { return "找回" }
        return studio.nav.phase == .question && TaskChange.parse(studio.draft) == nil ? "补充" : "开始"
    }
    var body: some View {
        HStack(spacing:11) {
            Menu {
                ForEach(DriveMode.allCases) { mode in
                    Button { studio.preferences.mode = mode } label: {
                        Label(mode.title,systemImage:mode == studio.preferences.mode ? "checkmark" : mode.symbol)
                    }
                }
            } label: {
                Label(studio.preferences.mode.title,systemImage:studio.preferences.mode.symbol)
                    .font(.system(size:12.5,weight:.medium)).foregroundStyle(Color.tide)
            }.menuStyle(.borderlessButton).fixedSize().help(studio.preferences.mode.hint)
            Divider().frame(height:20)
            if voice.live {
                VoicePulse(level:voice.level,active:voice.phase == .hearing)
                Text(voice.draft.isEmpty ? voice.message : voice.draft).lineLimit(2)
                Spacer()
                Button("取消") { voice.cancel() }.buttonStyle(.plain)
            } else {
                CommandEditor(text: $studio.draft, ticket: studio.focusTicket,
                              placeholder: studio.nav.phase == .question ? "补充说明…" : "输入指令…",
                              size: 15, onCancel: floating ? { studio.toggleComposer() } : nil) { studio.submit() }
                    .frame(maxWidth: .infinity)
                    .frame(height: studio.draft.contains("\n") || studio.draft.count > (floating ? 17 : 28) ? 66 : 21)
            }
            if studio.preparing {
                CircleButton(symbol:"stop.fill",title:"停止准备",size:32) { studio.stop() }
            } else if studio.draft.trimmed.isEmpty || voice.live {
                if floating || voice.live {
                    CircleButton(symbol:voice.live ? "stop.fill" : "mic.fill",title:voice.live ? "停止录入" : "语音输入",size:32) {
                        studio.toggleVoice()
                    }
                } else {
                    CircleButton(symbol:"mic",title:"听写到输入框",size:32) { studio.startVoice(.dictation) }
                }
            } else {
                Button { studio.submit() } label: {
                    Image(systemName:"arrow.up").font(.system(size:15,weight:.bold))
                        .frame(width:32,height:32).foregroundStyle(.white).background(Color.tide,in:Circle())
                }.buttonStyle(.plain).accessibilityLabel(submitLabel).help(submitLabel + " ↩")
            }
            if floating {
                CircleButton(symbol:"xmark",title:"收起",size:26) { studio.toggleComposer() }
            }
        }.padding(.leading,17).padding(.trailing,10).padding(.vertical,10)
            .card(corner:20,line:Color.tide.opacity(0.22),shadow:!floating)
    }
}

struct HomeRun: View {
    @ObservedObject var studio: Studio
    @ObservedObject var nav: Navigator
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Flag(nav.phaseTitle, nav.phase.tint)
                Text(nav.trip?.title ?? "").font(.system(size: 14, weight: .medium)).lineLimit(1)
                Spacer()
                if !nav.phase.active {
                    CircleButton(symbol: "xmark", title: "收起结果", size: 24) { nav.reset() }
                }
            }
            Text(nav.status).font(.system(size: 14)).lineSpacing(4).textSelection(.enabled).foregroundStyle(
                Color.bodyInk)
            MemoryStrip(nav: nav)
            HStack {
                if nav.phase.active {
                    RunButtons(nav: nav, stop: studio.stop)
                } else {
                    Button("查看记录") {
                        studio.selectedTrip = nav.trip?.id
                        studio.open(.journal)
                    }.buttonStyle(PressStyle(.quiet, compact: true))
                }
                if nav.phase == .failed && nav.status.contains("权限") {
                    Button("检查权限") { studio.open(.access) }.buttonStyle(PressStyle(.tinted, compact: true))
                }
                if !nav.ink.visible.isEmpty {
                    Button("清除标注") { nav.clearInk() }.buttonStyle(PressStyle(.quiet, compact: true))
                }
            }
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading).card()
    }
}
struct RunButtons: View {
    @ObservedObject var nav: Navigator
    var stop: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            if nav.phase == .approval || nav.phase == .guiding, let prompt = nav.checkpoint {
                Button(nav.phase == .guiding ? "我做好了" : "确认这一步") { nav.accept(id: prompt.id) }
                    .buttonStyle(PressStyle(.strong, compact: true))
            } else if nav.phase == .paused {
                Button("继续") { nav.resume() }.buttonStyle(PressStyle(.strong, compact: true))
            } else if nav.running && nav.phase != .question {
                Button("暂停") { nav.pause() }.buttonStyle(PressStyle(.quiet, compact: true))
            }
            if nav.phase.active {
                Button(nav.phase == .approval ? "取消" : "停止", action: stop).buttonStyle(PressStyle(.stop, compact: true))
            }
        }
    }
}

struct VoiceOptions: View {
    @ObservedObject var studio: Studio
    var body: some View {
        if let review = studio.voiceReview {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("核对语音", systemImage: "ear.badge.checkmark").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Button("本机重说") { studio.repeatLocally(from: review.id) }
                        .buttonStyle(PressStyle(.tinted, compact: true))
                        .disabled(studio.voice.live || studio.call.active || studio.preparing || studio.lab.running != nil)
                        .help("仅在本机听一句新的指令。原来的两条候选都不会执行。")
                    Button("丢弃") { studio.recoverVoice(nil, from: review.id) }
                        .buttonStyle(PressStyle(.flat, compact: true))
                }
                ForEach(review.options.indices, id: \.self) { i in
                    HStack {
                        Text(review.options[i]).font(.system(size: 13)).lineLimit(2)
                        Spacer(minLength: 8)
                        Button("填入") { studio.recoverVoice(i, from: review.id) }.buttonStyle(PressStyle(.tinted, compact: true))
                    }
                }
            }.padding(12).background(Color.tide.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

struct ReturnHint: View {
    let task: ParkedTask
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.stack").accessibilityHidden(true)
            Text("可能是任务 \(task.number) · \(task.progress)").lineLimit(2)
            Spacer(minLength: 0)
            Text("未切换").foregroundStyle(Color.subtle)
        }
        .font(.system(size: 12.5, weight: .medium)).foregroundStyle(Color.tide)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(Color.tide.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
        .accessibilityElement(children: .combine)
    }
}

struct PausedWork: View {
    @ObservedObject var studio: Studio
    @ObservedObject var nav: Navigator
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("暂存的任务", systemImage: "rectangle.stack")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Text("仅在本机保留 1 小时").font(.system(size: 12)).foregroundStyle(Color.subtle)
            }
            ForEach(nav.parked) { task in
                HStack(spacing: 12) {
                    Text(String(task.number)).font(.system(size: 13, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .background(Color.tide.opacity(0.09), in: Circle()).foregroundStyle(Color.tide)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 7) {
                            if let role = nav.taskChoices.position(of: task) {
                                Text(role)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Color.tide)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Color.tide.opacity(0.09), in: Capsule())
                                    .fixedSize()
                                    .help("与口令「回到最初的任务」和「切回上一个任务」对应")
                            }
                            Text(task.nickname.map { $0 + "  ·  " + task.title } ?? task.title)
                                .font(.system(size: 14, weight: .medium)).lineLimit(1)
                        }
                        let progress = task.progress
                        Text("\(task.app) · \(progress) · 可以说「\(task.suggestedCommand)」")
                            .font(.system(size: 12)).foregroundStyle(Color.subtle).lineLimit(2)
                    }
                    Spacer()
                    TaskNameButton(nav: nav, item: task).disabled(studio.preparing || studio.voice.live)
                    Button(task.readOnly ? "核对" : "切回") { studio.chooseTask(task) }
                        .buttonStyle(PressStyle(.outline, compact: true))
                        .disabled(
                            studio.preparing || studio.voice.live || studio.call.active || studio.lab.running != nil
                        )
                        .accessibilityLabel((task.readOnly ? "核对任务 " : "切回任务 ") + String(task.number))
                    CircleButton(symbol: "xmark", title: "放弃暂存任务 \(task.number)", size: 22) {
                        nav.discardTask(task.id)
                    }
                }
            }
        }.padding(16)
            .background(Color.tide.opacity(0.035), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.outline))
    }
}

struct TaskNameButton: View {
    @ObservedObject var nav: Navigator
    let item: ParkedTask
    @LocalState private var visible = false
    @LocalState private var text = ""
    @LocalState private var feedback = ""
    @FocusState private var focused: Bool
    private func update(_ value: String) {
        do {
            try nav.nameTask(item.id, value)
            visible = false
        } catch { feedback = error.localizedDescription }
    }

    var body: some View {
        CircleButton(
            symbol: item.nickname == nil ? "tag" : "tag.fill", title: "为暂存任务 \(item.number) 取名", color: .tide, size: 26
        ) {
            text = item.nickname ?? ""
            feedback = ""
            visible = true
        }
        .popover(isPresented: $visible, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 12) {
                Text("给任务 \(item.number) 取名").font(.system(size: 15, weight: .semibold)).foregroundStyle(Color.heading)
                TextField("例如「行程」", text: $text)
                    .textFieldStyle(.roundedBorder).focused($focused)
                    .onSubmit { update(text) }
                    .accessibilityLabel("暂存任务名称")
                if !feedback.isEmpty {
                    Text(feedback).font(.system(size: 12)).foregroundStyle(Color.sunset)
                } else {
                    Text("以后可以说「返回名为\(text.trimmed.nilIfEmpty ?? "行程")的任务」。仅随本次暂存保留。")
                        .guideText(12).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if item.nickname != nil {
                        Button("移除名称") { update("") }.buttonStyle(PressStyle(.flat, compact: true))
                    }
                    Spacer()
                    Button("取消") { visible = false }.buttonStyle(PressStyle(.quiet, compact: true))
                        .keyboardShortcut(.cancelAction)
                    Button("使用") { update(text) }.buttonStyle(PressStyle(.strong, compact: true))
                        .disabled(text.trimmed.isEmpty)
                }
            }.frame(width: 286).padding(18)
                .onAppear { focused = true }
        }
    }
}
