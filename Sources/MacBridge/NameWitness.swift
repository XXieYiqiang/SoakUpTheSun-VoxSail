import AVFoundation
import Speech
import Foundation
import SailCore

/// Check only the letters the planner is about to write. A different
/// spelling is evidence of uncertainty only when the same, unambiguous
/// context encloses both values. The local candidate never leaves here.
enum SpellingComparison {
    typealias Sample = (words:String, start:Double, end:Double, stable:Bool)

    struct Observations {
        private(set) var previous:Sample?
        private(set) var latest:Sample?

        mutating func receive(_ words:String,start:Double,end:Double,final:Bool) {
            // Formatting updates over the same samples replace that reading.
            // They neither prove agreement nor evict the preceding interval.
            if let current = latest, !final, current.start == start, current.end <= end {
                if current.end < end { previous = current }
            } else { previous = nil }
            let stable = final || (previous?.words == words && previous?.start == start)
            latest = (words,start,end,stable)
        }

        // The onset queue could not prove a normal pause. Neither this
        // observation nor its timing may be used for dispatch. Require
        // two growing acoustic intervals belonging to this caption only.
        func disputedTail(_ value:String, in words:String, origin:Double,
                          boundary:Range<Double>, run:Double, span:Double,
                          lastCaption:Double, now:Double) -> Bool {
            guard let previous, let latest, (0.2...40).contains(span),
                  boundary.contains(run), boundary.contains(origin + latest.start),
                  boundary.upperBound <= lastCaption, lastCaption <= now,
                  previous.start == latest.start, previous.start < previous.end, previous.end < latest.end,
                  origin + previous.end >= run + span - 0.32,
                  origin + previous.end >= boundary.upperBound,
                  origin + latest.end <= now, now - (origin + latest.end) <= 3,
                  Duration.seconds(abs(origin + latest.end - lastCaption)) <= SpeechRechecks.quiet,
                  latest.words.count <= 240, previous.words.count <= 240,
                  normalized(previous.words) == normalized(latest.words) else { return false }
            return conflictingTail(value,in:words,local:latest.words)
        }

        private func normalized(_ text:String) -> String {
            text.filter { !$0.isWhitespace && !$0.isPunctuation }.lowercased()
        }

        // A different length, a missing word or a changed ending alone
        // cannot prove a conflict. Locate the value by a unique preceding
        // context and a unique shared fragment inside the value. Count
        // substitutions separately on each flank so that dropping a
        // prefix and adding a suffix cannot look like a replacement.
        private func conflictingTail(_ value:String, in words:String, local:String) -> Bool {
            guard (2...32).contains(value.count), value.allSatisfy(\.isLetter), words.count <= 240,
                  let range = words.range(of:value,options:.literal),
                  normalized(String(words[range.upperBound...])).isEmpty else { return false }
            let prefix = normalized(String(words[..<range.lowerBound]))
            let other = normalized(local)
            let target = value.lowercased()
            // Two-sided slot comparisons use two letters per side. Here
            // both anchors are single-sided, so require that much at each.
            let width = 4
            let anchor = String(prefix.suffix(max(width, (prefix.count + 1) / 2)))
            func unique(_ part:String, in s:String) -> Range<String.Index>? {
                guard let found = s.range(of:part,options:.literal),
                      s.range(of:part,options:[.literal,.backwards]) == found else { return nil }
                return found
            }
            guard anchor.count >= width, unique(target,in:prefix + target) != nil,
                  unique(anchor,in:prefix + target) != nil,
                  let match = unique(anchor,in:other) else { return false }
            let heard = String(other[match.upperBound...])
            guard (2...32).contains(heard.count), heard.allSatisfy(\.isLetter),
                  !heard.contains(target), !target.contains(heard) else { return false }
            let size = max(width, (max(heard.count,target.count) + 2) / 3)
            guard min(heard.count,target.count) >= size + 2 else { return false }
            func replacements(_ a:Substring, _ b:Substring) -> Int {
                let edits = a.difference(from:b)
                return min(edits.insertions.count,edits.removals.count)
            }
            for start in target.indices.dropFirst().dropLast(size) {
                let piece = String(target[start...].prefix(size))
                guard let a = unique(piece,in:target), let b = unique(piece,in:heard) else { continue }
                let left = target[..<a.lowerBound], otherLeft = heard[..<b.lowerBound]
                let right = target[a.upperBound...], otherRight = heard[b.upperBound...]
                if !otherLeft.isEmpty, !otherRight.isEmpty, left != otherLeft, right != otherRight,
                   replacements(left,otherLeft) + replacements(right,otherRight) >= 2 { return true }
            }
            return false
        }
    }

    // A decoder can keep extending the sentence long after a disputed word
    // stopped changing. Compare only the independently delimited value in
    // successive observations. Neither spelling can authorize an action.
    static func disputes(_ value:String, in words:String, latest:Sample, previous:Sample?,
                         origin:Double, onset:Double, pause:LiveInputTiming.Pause, now:Double,
                         discarded:((String) -> Bool)? = nil) -> Bool {
        guard pause.current(for:onset,now:now), latest.end > latest.start,
              origin + latest.end >= pause.time - 0.32,
              origin + latest.end <= now else { return false }
        let aligned = abs(origin + latest.start - onset) < 0.45
        if latest.stable && aligned {
            return disputes(value,in:words,local:latest.words,atBoundary:true,discarded:discarded)
        }
        guard let previous, previous.start == latest.start, previous.end > previous.start,
              previous.end < latest.end, origin + previous.end >= pause.time - 0.32 else { return false }
        // The first provisional segment can start at the beginning of
        // capture, including leading silence. Only two growing intervals
        // with matching full context may veto a terminal value in that case.
        let leadingSilence = latest.start == 0 && origin <= onset &&
            Duration.seconds(onset - origin) <= SpeechRechecks.quiet
        guard aligned || leadingSilence else { return false }
        return disputes(value,in:words,local:latest.words,corroborating:previous.words,
                        atBoundary:true,discarded:discarded,terminalOnly:!aligned)
    }

    static func disputes(_ value:String, in words:String, local:String, corroborating:String? = nil,
                         atBoundary:Bool = false, discarded:((String) -> Bool)? = nil,
                         terminalOnly:Bool = false) -> Bool {
        guard (2...32).contains(value.count), value.allSatisfy(\.isLetter),
              words.count <= 240, local.count <= 240,
              let range = words.range(of:value,options:.literal),
              words[range.upperBound...].range(of:value,options:.literal) == nil else { return false }
        func context(_ s:Substring) -> [Character] {
            s.filter { !$0.isWhitespace && !$0.isPunctuation }.map { $0 }
        }
        let prefix = context(words[..<range.lowerBound])
        let left = prefix.suffix(2)
        let right = context(words[range.upperBound...]).prefix(2)
        if atBoundary, right.isEmpty, left.count == 2 {
            // At the end of a stable, time-aligned utterance the entire
            // preceding context must agree. A disagreement can only
            // request clarification. Neither spelling supplies input.
            let other = context(local[...])
            if let corroborating {
                guard corroborating.count <= 240, context(corroborating[...]) == other else { return false }
            }
            let offset = other.count - prefix.count - value.count
            guard offset >= 0, other.dropFirst(offset).starts(with:prefix),
                  offset == 0 || discarded?(String(other.prefix(offset))) == true,
                  other.suffix(value.count).allSatisfy(\.isLetter) else { return false }
            return String(other.suffix(value.count)).lowercased() != value.lowercased()
        }
        guard !terminalOnly, left.count == 2, right.count == 2 else { return false }
        let length = value.count
        func slot(_ text:[Character]) -> ArraySlice<Character>? {
            guard text.count >= left.count + length + right.count else { return nil }
            var match:ArraySlice<Character>?
            for start in left.count...(text.count - length - right.count) {
                let end = start + length
                guard text[start-left.count..<start].elementsEqual(left),
                      text[end..<end+right.count].elementsEqual(right) else { continue }
                guard match == nil else { return nil }
                match = text[start..<end]
            }
            return match
        }
        guard let heard = slot(context(words[...])), heard.elementsEqual(value),
              let other = slot(context(local[...])), other.allSatisfy(\.isLetter) else { return false }
        guard String(heard).lowercased() != String(other).lowercased() else { return false }
        if let corroborating {
            guard corroborating.count <= 240, let earlier = slot(context(corroborating[...])),
                  earlier.elementsEqual(other) else { return false }
        }
        return true
    }
}

/// A one-way pulse from a local reader. No spelling, decision, target or
/// credential can be supplied by the preparation path.
struct LocalPreparationClock {
    struct Pulse: Sendable {
        let start, end: Double
        let revision: Int
    }
    private var through: Double?
    private var lastPulseEnd: Double?
    private var revision = 0
    mutating func accept(start:Double, end:Double, now:Double, onset:Double? = nil) -> Pulse? {
        guard start.isFinite, end.isFinite, end > start, start >= 0, (-0.1...1).contains(now-end)
        else { return nil }
        // Progressive transcription can keep the same start for multiple
        // utterances. Rearm only for a new measured onset covered by this
        // result. A late result for the preceding utterance cannot pulse.
        if let onset, !onset.isFinite || onset >= end { return nil }
        let start = max(start,onset ?? start)
        revision += 1
        // The RMS detector needs several active slices. A cumulative
        // transcript can cross the next onset just before that detector
        // confirms it. Compare with the last emitted pulse as well as the
        // last seen result, without replaying an earlier audio range.
        let freshRun = onset.map { $0 > (lastPulseEnd ?? $0) } ?? false
        if let through, start <= through, !freshRun || end <= through {
            self.through = max(through,end)
            return nil
        }
        through = end
        lastPulseEnd = end
        return Pulse(start:start,end:end,revision:revision)
    }
}

/// One bounded, local-only reader per active microphone lease. It has
/// no authority to start a task or communicate with a service.
@MainActor final class NameWitness {
    private var feed: AsyncStream<MonoConverter.Block>.Continuation?
    private var worker: Task<Void,Never>?
    private var origin: TimeInterval?
    private var observations = SpellingComparison.Observations()
    private var live = false
    private var pulse = LocalPreparationClock()
    private var notify: (@MainActor (LocalPreparationClock.Pulse?) -> Void)?
    static var enabled: Bool { UserDefaults.standard.object(forKey:"VoxSailLocalSpeechPreparation") as? Bool ?? true }


    func start(_ source:VoiceSampleQueue, policy:ListeningPolicy,
               latestOnset: (@MainActor () -> Double?)? = nil,
               onHint: (@MainActor (LocalPreparationClock.Pulse?) -> Void)? = nil) {
        #if compiler(>=6.2)
        guard #available(macOS 26.0,*), worker == nil, !policy.appleNetwork,
              policy.decoder != .system || VoiceInput.speechStatus == .authorized else { return }
        let pipe = AsyncStream<MonoConverter.Block>.makeStream(bufferingPolicy:.bufferingOldest(96))
        source.witness = pipe.continuation
        source.witnessOverflow = { [weak self] in
            Task { @MainActor in
                self?.close()
                LatencyTrace.record(.localSpeechHint,outcome:.busy)
            }
        }
        if Self.enabled { notify = onHint }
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
                        self.observations.receive(text,start:start,end:end,final:final)
                        if let origin = self.origin, let notify = self.notify,
                           !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                           let signal = self.pulse.accept(start:origin+start,end:origin+end,
                                                          now:ProcessInfo.processInfo.systemUptime,
                                                          onset:latestOnset?()) {
                            notify(signal)
                        }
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
        guard live, let origin, let onset, let span, let latest = observations.latest, latest.stable,
              abs(origin + latest.start - onset) < 0.45,
              abs(origin + latest.end - onset - span) < 0.32,
              (0...3).contains(ProcessInfo.processInfo.systemUptime - (origin + latest.end))
        else { return nil }
        return latest.words
    }

    func disputedTail(_ value:String, in words:String, boundary:Range<Double>,
                      run:Double, span:Double, lastCaption:Double, now:Double) -> Bool {
        guard live, let origin else { return false }
        return observations.disputedTail(value,in:words,origin:origin,boundary:boundary,run:run,
                                        span:span,lastCaption:lastCaption,now:now)
    }

    // A final recognition segment can include trailing silence beyond
    // the Live transcript. Require a separately measured pause matching
    // this exact onset and end before discounting that silence.
    func disputes(_ value:String, in words:String, onset:Double, pause:LiveInputTiming.Pause,
                  discarded:((String) -> Bool)? = nil) -> Bool {
        guard live, let origin, let latest = observations.latest else { return false }
        return SpellingComparison.disputes(value,in:words,latest:latest,previous:observations.previous,
                                          origin:origin,onset:onset,pause:pause,
                                          now:ProcessInfo.processInfo.systemUptime,discarded:discarded)
    }

    func close() {
        guard live else { return }
        live = false
        notify?(nil)
        notify = nil
        pulse = LocalPreparationClock()
        feed?.finish()
        feed = nil
        worker?.cancel()
        worker = nil
        observations = SpellingComparison.Observations()
        origin = nil
    }
}
