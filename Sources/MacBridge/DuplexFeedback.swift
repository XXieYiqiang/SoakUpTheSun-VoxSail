import Foundation
import SailCore

/// Display state only. Neither a caption nor the absence of a response can
/// authorize an operation. Each new speech onset retires the previous timer.
struct DuplexFeedback {
    private enum Phase {
        case idle, listening, waiting(TimeInterval), resolved
    }

    private var phase: Phase = .idle
    private var turn = 0
    private(set) var line = ""
    private(set) var source = ""
    var recovering = false
    var spelling = false
    var hasReply = false
    private(set) var isChat = false
    private var macText = false
    private var finalText = false

    mutating func speech(_ number: Int) {
        turn = number
        phase = .listening
        line = ""
        source = ""
        hasReply = false
        isChat = false
        macText = false
        finalText = false
    }

    mutating func quiet(_ number: Int, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard turn == number, case .listening = phase else { return }
        phase = .waiting(now)
    }

    /// This line is visual only. Do not feed an unverified preview back to
    /// the recognizer or to the navigator. Each update replaces the line.
    mutating func heard(_ number: Int, text: String, fromMac: Bool, final: Bool) {
        guard turn == number, turn > 0, !text.isEmpty, !isChat, !finalText,
              !macText || fromMac else { return }
        line = text
        macText = fromMac
        finalText = final
        source = final ? "听到" : "正在听"
    }

    mutating func ignored() {
        if !line.isEmpty && !isChat {
            source = "听到 · 非指令"
            finalText = true
        }
        resolve()
    }

    mutating func chat(_ number: Int, text: String, fromMac: Bool) {
        guard turn == number, turn > 0, !text.isEmpty else { return }
        line = text
        source = fromMac ? "本机听写" : "实时模型 听写"
        isChat = true
    }

    mutating func resolve() { phase = .resolved }

    func prompt(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String? {
        switch phase {
        case .idle, .resolved: return nil
        case .listening: return "正在听…"
        case .waiting(let start):
            if now - start < 4 {
                return isChat ? "正在回答…" : "听到了，正在理解…"
            }
            if isChat { return "已收到这句话，实时模型 还没有回复。你可以继续说。" }
            if !spelling && !recovering {
                return "听到了声音，尚未收到实时转写。可以继续补充或重复刚才的话。"
            }
            return "听到了声音，尚未收到回复。可以直接再说一次。"
        }
    }
}

/// Count PCM samples, not timer callbacks. A scheduling delay can deliver
/// several packets together. Never retain audio or infer words from volume.
struct DuplexInputCheck {
    enum Hint: String {
        case silent = "麦克风输入为静音，请检查所选设备。"
        case faint = "麦克风声音很小，请靠近麦克风或检查输入音量。"
        case noText = "有声音，暂未收到新听写。"
        case muted = "麦克风已变为静音，请检查输入设备。"
    }

    private(set) var hint: Hint?
    private var recognized = false
    private var samples = 0
    private var quiet = 0
    private var strong = 0
    private var silent = 0
    private var peakInWindow = 0
    private var nextCheck = VoiceWire.rate * 6
    private var hintUntil = 0

    static func peak(_ bytes: Data) -> Int {
        bytes.withUnsafeBytes { raw in
            var high = 0
            for i in stride(from: 0, to: raw.count - 1, by: 2) {
                let word = raw.loadUnaligned(fromByteOffset: i, as: Int16.self)
                high = max(high, abs(Int(Int16(littleEndian: word))))
            }
            return high
        }
    }

    mutating func wordsArrived() {
        self = Self()
        recognized = true
    }

    mutating func record(peak: Int, frames: Int = VoiceWire.rate * 80 / 1000) {
        guard frames > 0 else { return }
        samples += frames
        peakInWindow = max(peak, peakInWindow)
        silent = peak < 2 ? silent + frames : 0
        // After confirmed speech, low background noise must not keep
        // the missing-transcript hint alive for the rest of the call.
        let threshold = recognized ? 512 : 164
        if hint == .noText, samples >= hintUntil { hint = nil }
        quiet = peak < threshold ? quiet + frames : 0
        if peak >= threshold { strong += frames }
        if quiet >= VoiceWire.rate {
            strong = 0
            if hint == .noText { hint = nil }
        }
        if peak >= 2 && (hint == .silent || hint == .muted) { hint = nil }
        if peak >= 164 && hint == .faint { hint = nil }
        if recognized && silent >= VoiceWire.rate * 10 {
            hint = .muted
            return
        }
        guard samples >= nextCheck else { return }
        if !recognized && peakInWindow < 2 { hint = .silent }
        else if !recognized && peakInWindow < 164 { hint = .faint }
        // Peaks cannot distinguish room sound from another utterance.
        // Once transcripts work, only an actual mute warrants a warning.
        else if !recognized && strong >= VoiceWire.rate * 2 {
            hint = .noText
            hintUntil = samples + VoiceWire.rate * 4
        }
        else { return }
        nextCheck = samples + VoiceWire.rate * 30
        strong = 0
        peakInWindow = 0
    }
}
