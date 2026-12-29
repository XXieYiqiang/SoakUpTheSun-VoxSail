import Foundation
import SailCore

/// A deterministic dry run. No NSApplication, display API, input driver or credential
/// services are initialized. A successful parse is not a promise that a target exists.
enum OfflinePlan {
    static let usage = """
        声帆 VoxSail
          VoxSail                         恢复上次页面，首次打开实时对话
          VoxSail --live                  打开实时对话，不开始共享
          VoxSail --plan '打开日历'        仅解析指令，在终端预览本机步骤
          VoxSail --plan -                从标准输入读到结尾，多行视为同一条指令
          VoxSail --plan-voice '口令'     按完整口述指令解析文字，不开麦或操作屏幕
          VoxSail --check                 检查设备数量、本机识别能力和权限，不申请权限
          VoxSail --devices               打开系统权限和本机测试，不自动测试
          VoxSail --inspect-trial         只检查独立试验窗口的可见性和按钮识别，不输入
          VoxSail --inspect-trial --relay 只读切回多个独立进程，核对替代窗拦截，不输入
          VoxSail --test-microphone       在已授权时开启所选麦克风 5 秒，只报告音量
          VoxSail --check-media           用静音样本和图标检查本机 WebRTC
          VoxSail --render-ui 路径         将合成界面输出到指定文件夹
            加 --live-only               只输出实时对话设置的两个尺寸
          VoxSail --help                  显示帮助
        --plan 和 --plan-voice 不会触发真实输入、录音、屏幕录制或网络服务请求。
        """
    static func printPlan(_ input: String, voice: Bool = false) throws {
        var text = input.trimmed
        let form = voice ? SpokenForm(text) : nil
        if let form {
            if form.replacement { print("识别为插入新任务。") }
            print("口述分步填写。实际操作时会按所选模式逐步核对目标和正文。")
            text = form.request
        } else {
            switch TaskChange.parse(text) {
            case .begin(let goal):
                print("识别为插入新任务。")
                text = goal
            case .incomplete: throw SailError(TaskChange.hint)
            case .stop:
                print("识别为停止。预览没有执行操作。")
                return
            case nil: break
            }
            if voice, SpokenForm.needsReview(text) { throw SailError(SpokenForm.guidance) }
            if TaskReference.unfinishedRevision(text) { throw SailError(TaskReference.clarification) }
            if TaskReference.parse(text) != nil {
                print("识别为找回暂存任务。预览没有读取暂存区或切换窗口。")
                return
            }
        }
        if let cue = ConversationCue.recognize(text), cue != .dismiss, cue != .recall {
            print("识别为会话控制语。预览模式没有进行中的任务，该指令没有生效。")
            return
        }
        guard let plan = try form?.steps ?? Commands.parse(text) else { throw SailError("本机无法解析此指令。没有请求模型或读取屏幕。") }
        var descriptions = [String]()
        for step in plan {
            switch step {
            case .direct(let item):
                try Boundary().validate(item.action)
                descriptions.append(item.action.label)
            case .read, .holdPointer: descriptions.append(step.summary)
            case .locate(let name, let operation):
                let label = "「\(name)」"
                switch operation {
                case .activate: descriptions.append("选择" + label)
                case .click(let kind, let modifiers):
                    descriptions.append(modifiers.map(\.glyph).joined() + kind.title + label)
                case .hover: descriptions.append("移到" + label)
                case .mark(_, let title): descriptions.append("标出" + label + "，说明为「" + title + "」")
                case .drag(let destination): descriptions.append("将" + label + "拖动到「" + destination + "」")
                }
            }
        }
        print("仅预览 \(descriptions.count) 步，未执行、未识屏、未联网。")
        for (i, step) in descriptions.enumerated() {
            let title = step.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }
                .joined()
            print("\(i+1). \(title)")
        }
    }
    static func dispatch(_ args: [String]) -> Int32? {
        guard let mode = args.dropFirst().first else { return nil }
        switch mode {
        case "--help", "-h":
            print(usage)
            return EXIT_SUCCESS
        case "--plan", "--plan-voice":
            do {
                let values = args.dropFirst(2)
                let request: String
                if values.count == 1, values.first == "-" {
                    let bytes = FileHandle.standardInput.readDataToEndOfFile()
                    guard bytes.count <= 96000, let text = String(data: bytes, encoding: .utf8) else {
                        throw SailError("请传入简短的 UTF-8 指令。")
                    }
                    request = text
                } else {
                    request = values.joined(separator: " ")
                }
                try printPlan(request, voice: mode == "--plan-voice")
                return EXIT_SUCCESS
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                return EXIT_FAILURE
            }
        default: return nil
        }
    }
}
