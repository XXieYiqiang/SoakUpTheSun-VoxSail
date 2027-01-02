#if VOX_RTC && canImport(VoxRTC)
import AVFoundation
import Foundation
import SailCore

enum NativeVoiceFailure: Error { case invalid, interrupted, backlog, permission, noSamples }

/// The encoder accepts the project's existing 24 kHz mono tap. Packet
/// duration, not the rate in the Opus SDP mapping, determines PCM count.
final class SpeechOpus {
    static let samples = VoiceWire.rate / 50
    static let bytes = samples * MemoryLayout<Int16>.stride
    private let converter: AVAudioConverter
    private let pcm: AVAudioPCMBuffer
    private let output: AVAudioCompressedBuffer

    init() throws {
        var layout = AudioStreamBasicDescription(mSampleRate: Double(VoiceWire.rate),
            mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Self.samples), mBytesPerFrame: 0, mChannelsPerFrame: 1,
            mBitsPerChannel: 0, mReserved: 0)
        guard let raw = AVAudioFormat(commonFormat:.pcmFormatInt16, sampleRate:layout.mSampleRate,
                                      channels:1, interleaved:false),
              let opus = AVAudioFormat(streamDescription:&layout),
              let codec = AVAudioConverter(from:raw, to:opus),
              let buffer = AVAudioPCMBuffer(pcmFormat:raw,frameCapacity:AVAudioFrameCount(Self.samples))
        else { throw SailError("系统未提供实时语音编码器。") }
        codec.primeMethod = .none
        codec.bitRate = 32000
        self.pcm = buffer
        self.converter = codec
        self.output = AVAudioCompressedBuffer(format:opus,packetCapacity:1,
                                             maximumPacketSize:max(1275,codec.maximumOutputPacketSize))
    }

    func compress(_ data:Data) throws -> Data {
        guard data.count == Self.bytes, let samples = pcm.int16ChannelData?[0] else {
            throw NativeVoiceFailure.invalid
        }
        pcm.frameLength = AVAudioFrameCount(Self.samples)
        data.copyBytes(to:UnsafeMutableRawBufferPointer(start:samples,count:Self.bytes))
        output.packetCount = 0
        output.byteLength = 0
        var sent = false
        var error:NSError?
        let result = converter.convert(to:output,error:&error) { [pcm] _, flag in
            if sent { flag.pointee = .noDataNow; return nil }
            sent = true
            flag.pointee = .haveData
            return pcm
        }
        guard result == .haveData, error == nil, sent, output.packetCount == 1,
              (1...1160).contains(output.byteLength) else { throw NativeVoiceFailure.invalid }
        return Data(bytes:output.data,count:Int(output.byteLength))
    }
}

/// Preserve the partial frame between callbacks; never send a zero-padded
/// syllable or splice the tail of a retired device into a new capture.
struct SpeechFramer {
    private(set) var remainder = Data()
    mutating func ingest(_ block:MonoConverter.Block, emit:(Data, TimeInterval) throws -> Void) throws {
        guard block.data.count.isMultiple(of:2), block.data.count <= LiveAudioPackets.backlogLimit else {
            throw NativeVoiceFailure.invalid
        }
        remainder.append(block.data)
        let bytes = SpeechOpus.bytes
        while remainder.count >= bytes {
            let oldest = block.time - Double(remainder.count) / Double(VoiceWire.rate * 2)
            try emit(remainder.prefix(bytes),oldest)
            remainder.removeFirst(bytes)
        }
    }
}

/// One writer (the detached sender) and one reader (incoming transcript).
/// No raw samples are held by the metrics object.
final class NativeVoiceTiming: @unchecked Sendable {
    private let lock = NSLock()
    private var measure = LiveInputTiming()
    func capture(_ blocks:[MonoConverter.Block]) {
        lock.withLock { measure.captured(blocks,now:ProcessInfo.processInfo.systemUptime) }
    }
    func sent(_ oldest:TimeInterval, _ began:TimeInterval, _ ms:Int) {
        lock.withLock {
            measure.sent(oldest:oldest,began:began,finished:ProcessInfo.processInfo.systemUptime,depth:ms)
        }
    }
    func ongoing(at now:TimeInterval) -> Bool {
        lock.withLock { measure.ongoing(at:now) }
    }
    var latestOnset:TimeInterval? { lock.withLock { measure.latestOnset } }
    func uncaptioned(since caption:TimeInterval?, now:TimeInterval) -> LiveInputTiming.Uncaptioned? {
        lock.withLock { measure.uncaptioned(since:caption,now:now) }
    }
    func settledRun(now:TimeInterval) -> TimeInterval? {
        lock.withLock { measure.settledRun(now:now) }
    }
    func pause(onset:TimeInterval,span:TimeInterval,now:TimeInterval) -> LiveInputTiming.Pause? {
        lock.withLock { measure.pause(onset:onset,span:span,now:now) }
    }
    func spellingPause(onset:TimeInterval,span:TimeInterval,now:TimeInterval) -> LiveInputTiming.Pause? {
        lock.withLock { measure.spellingPause(onset:onset,span:span,now:now) }
    }
    func claimOnset(_ mediaMS:Int?) -> TimeInterval? {
        lock.withLock { measure.claimOnset(mediaMS:mediaMS,at:ProcessInfo.processInfo.systemUptime) }
    }
    func caption() -> VoiceLog.InputTiming? {
        lock.withLock { measure.caption(at:ProcessInfo.processInfo.systemUptime) }
    }
}

final class NativeVoicePump {
    enum Status: Sendable {
        case level(peak:Int,frames:Int,stable:Bool)
        case failure(NativeVoiceFailure)
    }
    let updates: AsyncStream<Status>
    let timing = NativeVoiceTiming()
    private let epoch:UInt64
    private let uplink: NativeRTC
    private let work: Task<Void, Never>

    init(source:VoiceSampleQueue, pulses:AsyncStream<Void>, wake:AsyncStream<Void>.Continuation,
         link:NativeRTC, epoch:UInt64, codec:SpeechOpus) {
        let (updates, sink) = AsyncStream<Status>.makeStream(bufferingPolicy:.bufferingNewest(12))
        self.updates = updates
        uplink = link
        self.epoch = epoch
        work = Task.detached(priority:.userInitiated) { [timing] in
            let watchdog = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
                    wake.yield(())
                }
            }
            defer { watchdog.cancel(); wake.finish(); sink.finish() }
            let began = ContinuousClock.now
            var last = began
            var split = SpeechFramer()
            var peak = 0, frames = 0
            do {
                for await _ in pulses {
                    try Task.checkCancellation()
                    guard AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {
                        throw NativeVoiceFailure.permission
                    }
                    let blocks = try source.take()
                    if blocks.isEmpty {
                        if last.duration(to:.now) > .seconds(3) { throw NativeVoiceFailure.noSamples }
                        continue
                    }
                    last = .now
                    timing.capture(blocks)
                    for block in blocks {
                        try split.ingest(block) { pcm,oldest in
                            try Task.checkCancellation()
                            let now = ProcessInfo.processInfo.systemUptime
                            guard now-oldest < 1 else { throw NativeVoiceFailure.backlog }
                            let depth = try link.submit(codec.compress(pcm),epoch:epoch)
                            timing.sent(oldest,now,depth)
                            peak = max(peak,DuplexInputCheck.peak(pcm))
                            frames += SpeechOpus.samples
                            if frames >= 3*SpeechOpus.samples {
                                sink.yield(.level(peak:peak,frames:frames,stable:began.duration(to:last) >= .seconds(5)))
                                frames = 0
                                peak = 0
                            }
                        }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    link.mute(epoch)
                    sink.yield(.failure((error as? NativeVoiceFailure) ?? .invalid))
                }
            }
        }
    }

    func stop() {
        uplink.mute(epoch)
        work.cancel()
    }
}
#endif
