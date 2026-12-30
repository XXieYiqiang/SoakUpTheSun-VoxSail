import AVFoundation
import Speech
import Foundation
import SailCore

/// One bounded, local-only reader per active microphone lease. It has
/// no authority to start a task or communicate with a service.
@MainActor final class NameWitness {
    private var feed: AsyncStream<MonoConverter.Block>.Continuation?
    private var worker: Task<Void,Never>?
    private var origin: TimeInterval?
    private var latest: (words:String, start:Double, end:Double, stable:Bool)?
    private var live = false

    func start(_ source:VoiceSampleQueue, policy:ListeningPolicy) {
        #if compiler(>=6.2)
        guard #available(macOS 26.0,*), !policy.appleNetwork,
              policy.decoder != .system || VoiceInput.speechStatus == .authorized else { return }
        let pipe = AsyncStream<MonoConverter.Block>.makeStream(bufferingPolicy:.bufferingOldest(96))
        source.witness = pipe.continuation
        feed = pipe.continuation
        live = true
        worker = Task { [weak self] in
            var config = policy
            config.decoder = .fast
            defer { self?.close() }
            guard let unit = try? await LocalStreaming(policy:config,style:.continuous) else { return }
            defer { unit.cancel() }
            guard !Task.isCancelled, self?.live == true else { return }
            let reading = Task {
                do {
                    try await unit.segments { [weak self] text,start,end,final in
                        guard let self, self.live, start.isFinite, end.isFinite,
                              end > start, text.count <= 240 else { return }
                        let stable = final || (self.latest?.words == text && self.latest?.start == start)
                        self.latest = (text,start,end,stable)
                    }
                } catch {}
                pipe.continuation.finish()
            }
            defer { reading.cancel() }
            // Resample on a separate worker, never on the WebRTC sender.
            let pump = Task.detached(priority:.utility) { [weak self] in
                let rate = Double(VoiceWire.rate)
                guard let format = AVAudioFormat(commonFormat:.pcmFormatInt16, sampleRate:rate,
                                                 channels:1, interleaved:false),
                      let converter = try? MonoConverter(input:format, rate:16000) else { return }
                var origin: Double?
                var frames = 0
                for await block in pipe.stream {
                    guard !Task.isCancelled else { return }
                    let size = block.data.count/2
                    guard size > 0, let samples = AVAudioPCMBuffer(pcmFormat:format,
                        frameCapacity:AVAudioFrameCount(size)), let dst = samples.int16ChannelData?[0] else { return }
                    samples.frameLength = AVAudioFrameCount(size)
                    _ = block.data.copyBytes(to:UnsafeMutableRawBufferPointer(start:dst,count:size*2))
                    frames += size
                    let epoch = block.time - Double(frames)/rate
                    if let origin {
                        if abs(epoch-origin) > 0.20 { return }
                    } else {
                        origin = epoch
                        await self?.begin(at:epoch)
                    }
                    guard let audio = converter.convert(samples) else { return }
                    do { try await unit.push(audio.data) } catch { return }
                }
            }
            await withTaskCancellationHandler(operation:{ await pump.value },onCancel:{ pump.cancel() })
        }
        #endif
    }
    private func begin(at value: Double) { if live { origin = value } }

    func aligned(onset:Double?, span:Double?) -> String? {
        guard live, let origin, let onset, let span, let latest, latest.stable,
              abs(origin + latest.start - onset) < 0.45,
              abs(origin + latest.end - onset - span) < 0.32,
              (0...3).contains(ProcessInfo.processInfo.systemUptime - (origin + latest.end))
        else { return nil }
        return latest.words
    }

    func close() {
        live = false
        feed?.finish()
        feed = nil
        worker?.cancel()
        worker = nil
        latest = nil
        origin = nil
    }
}
