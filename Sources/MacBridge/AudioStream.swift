import AVFoundation
import Accelerate
import Foundation
import SailCore

/// This converter is owned by a single audio tap. Its PCM output contains no header
/// and is signed 16-bit mono. The remote protocols use 24 kHz. On-device streams use 16 kHz.
final class MonoConverter: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let output: AVAudioFormat
    struct Block: Sendable {
        var data: Data
        var rms: Double
        var time: TimeInterval
    }
    init(input: AVAudioFormat, rate: Int = VoiceWire.rate) throws {
        guard input.sampleRate > 0, input.channelCount > 0, rate == VoiceWire.rate || rate == 16000,
            let output = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: Double(rate), channels: 1, interleaved: false),
            let converter = AVAudioConverter(from: input, to: output)
        else { throw SailError("无法转换麦克风的音频格式。") }
        self.output = output
        self.converter = converter
        converter.primeMethod = .normal
    }
    func convert(_ buffer: AVAudioPCMBuffer) -> Block? {
        guard buffer.frameLength > 0, buffer.format == converter.inputFormat else { return nil }
        let inputLength = Double(buffer.frameLength)
        let expectedFrames = ceil(inputLength * output.sampleRate / buffer.format.sampleRate) + 4096
        guard expectedFrames <= 96000,
            let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(expectedFrames))
        else { return nil }
        var problem: NSError?
        var provided = false
        let status = converter.convert(to: result, error: &problem) { _, flags in
            guard !provided else {
                flags.pointee = .noDataNow
                return nil
            }
            provided = true
            flags.pointee = .haveData
            return buffer
        }
        guard status != .error, problem == nil else { return nil }
        return block(result)
    }
    func drain() -> Block? {
        guard let tail = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 16384) else { return nil }
        var problem: NSError?
        let status = converter.convert(to: tail, error: &problem) { _, state in
            state.pointee = .endOfStream
            return nil
        }
        guard status != .error, problem == nil else { return nil }
        return block(tail)
    }
    private func block(_ result: AVAudioPCMBuffer) -> Block? {
        if result.frameLength == 0 {
            return Block(data: Data(), rms: 0, time: ProcessInfo.processInfo.systemUptime)
        }
        guard let samples = result.int16ChannelData?[0] else { return nil }
        let count = Int(result.frameLength)
        var energy = 0.0
        for i in stride(from: 0, to: count, by: 2) {
            let value = Double(samples[i]) / 32768
            energy += value * value
        }
        return Block(
            data: Data(bytes: samples, count: count * 2), rms: sqrt(energy / Double((count + 1) / 2)),
            time: ProcessInfo.processInfo.systemUptime)
    }
}

/// Mono PCM16. A delayed main-actor wakeup can deliver several tap buffers at
/// once. Separate the WebKit message size from the allowed age of the audio.
enum LiveAudioPackets {
    private static let bytesPerSecond = VoiceWire.rate * MemoryLayout<Int16>.size
    static let packetSize = bytesPerSecond / 10
    static let backlogLimit = bytesPerSecond * 12 / 10

    static func split(_ blocks: [MonoConverter.Block]) throws -> [Data] {
        var bytes = Data()
        for block in blocks {
            guard block.data.count.isMultiple(of: MemoryLayout<Int16>.size) else {
                throw SailError("麦克风音频格式异常。")
            }
            guard block.data.count <= backlogLimit - bytes.count else {
                throw SailError("麦克风音频积压超过 1.2 秒。")
            }
            bytes.append(block.data)
        }
        if bytes.isEmpty { return [] }
        if bytes.count <= packetSize { return [bytes] }
        return stride(from: 0, to: bytes.count, by: packetSize).map { offset in
            bytes.subdata(in: offset..<min(bytes.count, offset + packetSize))
        }
    }
}

/// Raw audio never enters preferences. Keep a short prefix locally to avoid losing
/// initial consonants. Silent continuous listening does not open a network stream.
struct PreRoll: Sendable {
    var queue = [Data]()
    var byteCount = 0
    var triggered = false
    mutating func add(_ input: Data, begin: Bool) -> [Data] {
        if triggered { return [input] }
        queue.append(input)
        byteCount += input.count
        while byteCount > VoiceWire.rate && queue.count > 1 { byteCount -= queue.removeFirst().count }
        guard begin else { return [] }
        triggered = true
        defer {
            queue = []
            byteCount = 0
        }
        return queue
    }
}

@MainActor public struct CloudVoice {
    let service: VoiceService
    let credential: @MainActor () async throws -> String
    let debit: @MainActor (Int) throws -> Void
    public init(
        service: VoiceService = .openAI, credential: @escaping @MainActor () async throws -> String,
        debit: @escaping @MainActor (Int) throws -> Void
    ) {
        self.service = service
        self.credential = credential
        self.debit = debit
    }
}

/// A tap can finish its last buffer just as the user lets go of the shortcut. Preserve
/// the arrival order even if a main actor callback is still in the queue at that point.
final class VoiceSampleQueue: @unchecked Sendable {
    private let converter: MonoConverter
    // Both properties are installed before the tap starts, then owned by
    // the tap under its existing lock. A slow local reader cannot block take().
    var witness:AsyncStream<MonoConverter.Block>.Continuation?
    var witnessOverflow:(@Sendable () -> Void)?
    private var pending = [MonoConverter.Block]()
    private let lock = NSLock()
    private var failure: SailError?
    private var closed = false
    init(input: AVAudioFormat, rate: Int = VoiceWire.rate) throws {
        converter = try MonoConverter(input: input, rate: rate)
    }
    func push(_ raw: AVAudioPCMBuffer, at stamp: AVAudioTime? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, failure == nil else { return }
        guard pending.count < 150 else {
            failure = SailError("麦克风缓冲区已满。")
            return
        }
        guard var packet = converter.convert(raw) else {
            failure = SailError("麦克风音频格式转换失败。")
            return
        }
        if let stamp, stamp.isHostTimeValid, raw.format.sampleRate > 0 {
            // The tap's time denotes the first sample. Its callback can be
            // delayed by conversion or a busy main thread. Record the end
            // of the actual input buffer in the same uptime domain as HID.
            let end = AVAudioTime.seconds(forHostTime:stamp.hostTime)
                + Double(raw.frameLength) / raw.format.sampleRate
            if end.isFinite, end > 0, abs(end - packet.time) <= 2 {
                packet.time = min(packet.time, end)
            }
        }
        if !packet.data.isEmpty {
            pending.append(packet)
            // Optional consumer never backpressures the uplink. A gap
            // invalidates the local audio timeline for this call.
            if let witness {
                switch witness.yield(packet) {
                case .dropped:
                    self.witness = nil
                    witness.finish()
                    witnessOverflow?()
                    witnessOverflow = nil
                case .terminated:
                    self.witness = nil
                    witnessOverflow = nil
                default: break
                }
            }
        }
    }
    func take(final: Bool = false) throws -> [MonoConverter.Block] {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return [] }
        if let failure { throw failure }
        if final {
            closed = true
            guard let tail = converter.drain() else { throw SailError("未能取得完整的语音结尾，本句未提交。") }
            if !tail.data.isEmpty { pending.append(tail) }
        }
        defer { pending = [] }
        return pending
    }
}
