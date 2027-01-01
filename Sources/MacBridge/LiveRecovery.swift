import Foundation
import SailCore

/// Recovery belongs to a single interruption of an established call.
/// The original user deadline and media consent are never extended.
struct LiveRecovery {
    private(set) var breaks = 0
    private(set) var microphones = 0
    private var outage: ContinuousClock.Instant?
    private var resumed: ContinuousClock.Instant?
    private var down: Duration = .zero

    mutating func mediaReady(at now: ContinuousClock.Instant = .now) {
        if let outage { down += max(.zero, outage.duration(to: now)) }
        outage = nil
        resumed = now
    }

    mutating func mediaDelay(at now: ContinuousClock.Instant = .now) -> Duration? {
        if let resumed, resumed.duration(to: now) >= .seconds(30) {
            breaks = 0
            down = .zero
        }
        resumed = nil
        if outage == nil { outage = now }
        let elapsed = down + (outage?.duration(to: now) ?? .zero)
        // One immediate reconnect, then allow the route to settle. Do not
        // charge the same network wait both to the handshake and the pause.
        guard breaks < 6, elapsed >= .zero else { return nil }
        let due = Duration.seconds(breaks * (breaks + 1))
        let pause = breaks == 0 ? Duration.zero : max(.milliseconds(500), due - elapsed)
        guard elapsed + pause < .seconds(48) else { return nil }
        breaks += 1
        return pause
    }
    mutating func deviceDelay() -> Duration? {
        guard microphones < 3 else { return nil }
        microphones += 1
        return .milliseconds(180 << (microphones-1))
    }
    mutating func deviceStable() { microphones = 0 }
}

/// One per video track. The reader can still feed local observation while
/// the uplink is backing off. Only delivered frames advance its reference.
struct LiveFilm {
    // The JPEG preview, WebKit canvas and native decoder share a ceiling.
    // Each codec still rounds its own output to legal chroma dimensions.
    static let maximumSide = 1152
    static let peakFPS = 15
    static let maximumPredictions = 60
    static let maximumKeyAge = 8
    enum Sample { case wait, regular, refresh }
    enum Demand { case normal, queued, keyFrame }

    /// Keep the small luminance plane, never an extra full-resolution image.
    struct Reference {
        private let focus: Focus
        private let bounds: CGRect?
        private let title: Int?
        private let sample: Luma?

        init(_ frame: Snapshot) {
            focus = frame.focus
            bounds = frame.windowBounds
            title = frame.browserTitleID
            sample = frame.sample
        }

        // Thinning idle video requires an exact match, stronger than the
        // noise tolerance used while watching an active task.
        func samePresentation(as frame: Snapshot) -> Bool {
            guard let sample else { return false }
            return focus == frame.focus && bounds == frame.windowBounds &&
                title == frame.browserTitleID && sample == frame.sample
        }

        func changed(in frame: Snapshot) -> Bool {
            guard focus.sameWindow(as: frame.focus), focus.field == frame.focus.field,
                  bounds == frame.windowBounds, title == frame.browserTitleID,
                  let sample, let next = frame.sample, next.width == sample.width,
                  next.height == sample.height else { return true }
            // A small checkmark can be well below the navigation threshold.
            // Ignore isolated speckle and compare to the last successful
            // submission so several small edits can accumulate.
            if sample == next { return false }
            return next.difference(from: sample, threshold: 16) >= max(0.00012, 6 / Double(next.pixels.count))
        }
    }

    private var sent: Duration?
    private var key: Duration?
    private var predictions = 0
    private var quiet = 0
    private var repeats = 0
    private var cost: Duration = .zero
    private var backoff: Duration = .zero
    private var retry: Duration = .zero

    /// Never reopen the capture stream merely to change the polling rate.
    /// Keep enough local observations for speech and page-change checks.
    func interval(captureFPS: Int?) -> Duration {
        let rate = min(Self.peakFPS, max(1, captureFPS ?? Self.peakFPS))
        let minimum = Duration.seconds(1 / Double(rate))
        let idle = Duration.milliseconds(quiet * 30)
        return max(minimum, min(.milliseconds(210), max(idle, cost + cost / 4, backoff)))
    }

    /// Use a copy for a tentative send. Keep the copy on a wait or after
    /// handoff. A failed encode/validation never commits a send timestamp.
    mutating func sample(at time: Duration, change: Bool, demand: Demand = .normal,
                         prioritizeVoice: Bool = false, idleUnchanged: Bool = false) -> Sample {
        quiet = change ? 0 : min(7, quiet + 1)
        // A decoder request is reported only once the writer has taken
        // the preceding frame. Repair it on the very next observation.
        guard demand == .keyFrame || time >= retry else { return .wait }
        if demand == .queued {
            // Still waiting in the native queue. No prediction was made,
            // so leave the decoder chain intact and skip both encoders.
            slowDown(at: time)
            return .wait
        }
        let age = time - (sent ?? time)
        let still = idleUnchanged && !prioritizeVoice && !change && repeats > 0
        let refresh = demand == .keyFrame || key == nil || (!still && age >= .milliseconds(1200))
            || predictions >= Self.maximumPredictions || time - (key ?? time) >= .seconds(Self.maximumKeyAge)
        // Coalesce motion frames only while the microphone is active.
        // Local captures and requests for a fresh decoder reference keep
        // their normal cadence, including the very first frame.
        if prioritizeVoice, !refresh, predictions > 0, age < .milliseconds(112) { return .wait }
        if !refresh, !change {
            // Send a clean sample after movement, then thin out repeats.
            // Stay inside the four-second media freshness limit. Speech or
            // work immediately restores the 1.2 s planner preview budget.
            let spacing = Duration.milliseconds(still ? 2400 : min(860, 260 + repeats * 200))
            guard age >= spacing else { return .wait }
        }
        if !refresh, age < backoff { return .wait }
        retry = .zero
        sent = time
        repeats = change ? 0 : min(3, repeats + 1)
        if refresh {
            key = time
            predictions = 0
            return .refresh
        }
        predictions += 1
        return .regular
    }

    private mutating func slowDown(at time: Duration) {
        backoff = min(.milliseconds(640), max(.milliseconds(140), backoff * 2))
        retry = time + backoff
    }

    /// A dropped, already encoded picture invalidates dependent slices.
    mutating func discarded(at time: Duration, congested: Bool) {
        key = nil
        quiet = 0
        if congested { slowDown(at: time) }
    }

    mutating func delivered(work: Duration, constrained: Bool) {
        let observed = min(.milliseconds(320), max(.zero, work))
        cost += (observed - cost) / (observed > cost ? 2 : 4)
        if constrained {
            backoff = min(.milliseconds(360), max(.milliseconds(130), backoff + .milliseconds(40)))
        } else {
            backoff = backoff < .milliseconds(80) ? .zero : backoff * 3 / 4
        }
    }
}

/// One peer owns this permission. A replacement peer must receive its
/// own confirmation even if the call UUID survives a reconnection.
enum LiveCaptureState: Equatable {
    case connecting, ready(UUID), recording(UUID), closed

    mutating func confirm(_ call: UUID?) {
        guard self == .connecting, let call else { return }
        self = .ready(call)
    }

    mutating func microphone(active: Bool) {
        switch (self, active) {
        case (.ready(let call), true): self = .recording(call)
        case (.recording(let call), false): self = .ready(call)
        default: break
        }
    }
}

/// PCM16 at 24 kHz, local to a single microphone epoch. The live sender
/// creates this queue after the service acknowledges the session.
struct LivePCMQueue {
    static let packetMilliseconds = 40
    static let bytes = VoiceWire.rate * MemoryLayout<Int16>.size * packetMilliseconds / 1000
    private static let packetSeconds = Double(packetMilliseconds) / 1000
    private static let maximumBytes = 8 * VoiceWire.rate * MemoryLayout<Int16>.size
    // Even at maximum catch-up speed leave a full voice-onset reset
    // interval in the Web Audio clock between two separate utterances.
    private static let pausePackets = Int(ceil(LiveInputTiming.resetSeconds * LiveMediaPace.maximumRate / packetSeconds))
    private var pcm = Data()
    private var latestSample: TimeInterval?
    var pendingMilliseconds: Int { pcm.count * Self.packetMilliseconds / Self.bytes }
    func oldestSample(at now:TimeInterval) -> TimeInterval {
        min(latestSample ?? now, now) - Double(pcm.count) * Self.packetSeconds / Double(Self.bytes)
    }
    private(set) var dropped = false
    private(set) var skipped = 0
    private(set) var needsSilence = false
    // The disconnected import path is retained for buffered PCM replays.
    // Real-time capture never classifies a soft sample as disposable.
    private var foundVoice = false
    private var sentVoice = false
    private var quietFrames = 0
    var count:Int { pcm.count / Self.bytes }
    mutating func add(_ blocks:[MonoConverter.Block], connected:Bool) throws {
        for block in blocks {
            guard block.data.count.isMultiple(of:2) else { throw SailError("麦克风音频格式异常。") }
            if !block.data.isEmpty { latestSample = block.time }
            pcm.append(block.data)
        }
        if connected, pcm.count > Self.maximumBytes {
            // A long muted callback can be drained without losing a word.
            // Do this before checking the hard memory limit.
            trimSilence()
        }
        // A prefix must not be silently cut into a different command.
        if pcm.count > Self.maximumBytes {
            pcm.removeAll(keepingCapacity:false)
            needsSilence = true
            dropped = true
        }
        if !connected, !foundVoice {
            while count > 3 {
                if !quiet() {
                    guard count > 6 else { break }
                    if !isolatedNoise() { foundVoice = true; break }
                }
                advance()
            }
        }
    }
    mutating func take() -> Data? {
        while count > 0 && needsSilence {
            if quiet() { needsSilence = false }
            advance()
        }
        trimSilence()
        guard count > 0 else { return nil }
        let result = Data(pcm.prefix(Self.bytes))
        if DuplexInputCheck.peak(result) == 0 {
            quietFrames = min(Self.pausePackets, quietFrames + 1)
        } else {
            sentVoice = true
            quietFrames = 0
        }
        pcm.removeFirst(Self.bytes)
        return result
    }
    private mutating func trimSilence() {
        // A low peak alone is not evidence of silence. Retain every
        // nonzero sample, including soft consonants and background noise.
        // Count the required pause even when its audio is still queued.
        let keep = sentVoice ? Self.pausePackets - quietFrames : 0
        guard count > max(3,keep) else { return }
        let offset = keep * Self.bytes
        guard pcm.prefix(offset).allSatisfy({ $0 == 0 }) else { return }
        while count > max(3,keep), pcm.dropFirst(offset).prefix(Self.bytes).allSatisfy({ $0 == 0 }) {
            advance()
        }
    }
    /// Deliver a whole capture callback promptly. Never pad a short
    /// callback, split a sample, or exceed the existing media bridge limit.
    mutating func batch(includingTail:Bool = false) -> Data? {
        guard var data = take() else { return nil }
        let canFinish = includingTail && !needsSilence && !dropped
        let limit = LiveAudioPackets.packetSize
        // A 101–119 ms callback does not fit in one message. Sending
        // 80 ms first would leave less than a whole packet, which cannot
        // wake the sender. Leave one full packet for the next send instead.
        if count > 0, !canFinish || count >= 2 || data.count + pcm.count <= limit,
           let second = take() { data.append(second) }
        if canFinish, !pcm.isEmpty {
            let room = limit - data.count
            let extra = pcm.count <= room ? pcm.count : min(room, pcm.count - Self.bytes)
            guard extra > 0 else { return data }
            let tail = pcm.prefix(extra)
            if tail.contains(where:{ $0 != 0 }) {
                sentVoice = true
                quietFrames = 0
            }
            data.append(tail)
            pcm.removeFirst(extra)
        }
        return data
    }
    private mutating func advance() {
        pcm.removeFirst(Self.bytes)
        skipped += 1
    }
    private func quiet() -> Bool {
        DuplexInputCheck.peak(Data(pcm.prefix(Self.bytes))) < 330
    }
    private func isolatedNoise() -> Bool {
        // At most 1 ms above the quiet threshold in a 40 ms packet, and
        // below the normal speech onset level overall. Keep pre-roll.
        pcm.prefix(Self.bytes).withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var energy = 0.0, peaks = 0
            for offset in stride(from: 0, to: bytes.count, by: 2) {
                let sample = Int(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
                if abs(sample) >= 330 {
                    peaks += 1
                    if peaks > VoiceWire.rate / 1000 { return false }
                }
                energy += Double(sample * sample)
            }
            return energy < Double(bytes.count / 2) * 132 * 132
        }
    }
}

/// Estimate capture-to-first-text separately from Luna's decision. Only
/// sample levels and monotonic timestamps are kept, never audio or text.
/// The start of a voiced run is an estimate, not a server latency metric.
struct LiveInputTiming {
    static let resetSeconds: TimeInterval = 0.75
    private var onsets = UtteranceClock()
    mutating func claimOnset(mediaMS:Int?, at now:TimeInterval) -> TimeInterval? {
        onsets.claim(mediaMS:mediaMS,now:now)
    }
    private var onset:TimeInterval?
    // Estimate speech onset from short PCM slices, not an entire callback's
    // peak. A noisy tap can otherwise claim the following spoken sentence.
    // This observer neither filters nor holds back the audio sent to Live.
    private var candidate:TimeInterval?
    private var quiet = 0
    private var started = false
    private var voiced = 0
    private var lastSlice:TimeInterval?
    private var lastActive:TimeInterval?
    private var lastRun:TimeInterval?
    // The last slice belonging to a confirmed run. An isolated sound
    // still defers dispatch but cannot retime an older spelling check.
    private var runEnd:TimeInterval?
    // Read only. A preparation hint must not consume Live's onset queue.
    var latestOnset:TimeInterval? { lastRun }
    private var accumulated = 0
    private var energy = 0.0
    // The lower tail of recent RMS levels estimates the room, including a
    // fan or music. Use hysteresis and limit its rise during long utterances.
    private var levels = [Double]()
    private var cursor = 0
    private var room = 0.003
    private mutating func activity(_ rms:Double) -> Bool {
        if levels.count < 320 { levels.append(rms) } else { levels[cursor] = rms }
        cursor = (cursor + 1) % 320
        if cursor % 20 == 0 {
            let floor = levels.sorted()[levels.count / 6]
            let factor = floor < room ? 0.55 : started && levels.count >= 80 ? 0.055 : 0.30
            room += (min(0.034,floor) - room) * factor
        }
        let trigger = max(0.0065, room * 2.15)
        return rms >= (started && quiet < 10 ? trigger * 0.74 : trigger)
    }
    func ongoing(at now:TimeInterval) -> Bool {
        guard started, let lastActive, let lastSlice, let lastRun, now-lastRun < 16 else { return false }
        return (0...0.16).contains(now-lastSlice) && (0...0.20).contains(now-lastActive)
    }
    private var peakAge = 0
    private var peakBridge = 0
    private var peakDepth = 0
    private var samples = 0

    mutating func captured(_ blocks:[MonoConverter.Block], now:TimeInterval) {
        for block in blocks where !block.data.isEmpty {
            let rate = VoiceWire.rate
            let frames = block.data.count / 2
            let end = min(now,block.time)
            let size = rate / 100
            block.data.withUnsafeBytes { (bytes:UnsafeRawBufferPointer) in
                for i in 0..<frames {
                    let value = Double(Int16(littleEndian:bytes.loadUnaligned(fromByteOffset:i*2,as:Int16.self)))
                    energy += value * value
                    accumulated += 1
                    if accumulated == size {
                        let active = activity(sqrt(energy / Double(size)) / 32768)
                        let first = end - Double(frames - i - 1 + size) / Double(rate)
                        slice(active:active,start:first)
                        accumulated = 0
                        energy = 0
                    }
                }
            }
        }
    }

    private mutating func slice(active:Bool,start:TimeInterval) {
        if let prior = lastSlice, start - prior > 0.22 || start < prior - 0.12 {
            // Do not count a stalled capture callback as acoustic silence.
            if start - prior > 1 {
                levels.removeAll(keepingCapacity:true)
                room = 0.003
                cursor = 0
            }
            quiet = 0
            voiced = 0
            started = false
            candidate = nil
            lastRun = nil
            lastActive = nil
            runEnd = nil
        }
        lastSlice = start
        if !active {
            quiet = min(100,quiet + 1)
            if quiet >= 15 { candidate = nil; voiced = 0 }
            if quiet >= Int(Self.resetSeconds * 100) { started = false }
            return
        }
        quiet = 0
        lastActive = start + 0.01
        if started {
            runEnd = lastActive
            return
        }
        if candidate == nil || start - (candidate ?? start) > 0.25 {
            candidate = start
            voiced = 0
        }
        voiced += 1
        if voiced >= 8, let first = candidate, start - first >= 0.085 {
            lastRun = first
            runEnd = lastActive
            onsets.observed(at:first)
            if onset.map({ first - $0 > 12 }) ?? true { onset = first }
            candidate = nil
            started = true
        }
    }
    // Never infer the end from elapsed wall time. A matched local pause
    // supports diagnostics, but only a tight match may shorten dispatch.
    struct Pause {
        let time: TimeInterval
        let matchesSpeech: Bool
        let onset: TimeInterval
        let lastSample: TimeInterval

        // A slow planner can outlive the last recognition hypothesis.
        // Prove the same uninterrupted silence with fresh microphone data.
        func current(for start:TimeInterval, now:TimeInterval) -> Bool {
            onset == start && matchesSpeech && time > start && lastSample >= time &&
                (0...0.18).contains(now - lastSample)
        }
    }
    func pause(onset:TimeInterval, span:TimeInterval, now:TimeInterval) -> Pause? {
        guard quiet >= 55 else { return nil }
        return pause(onset:onset,span:span,now:now,ending:lastActive)
    }
    // Veto only. Never use this looser association to release a command.
    func settledRun(now:TimeInterval) -> TimeInterval? {
        guard quiet >= 55, let lastSlice, (0...0.18).contains(now-lastSlice) else { return nil }
        return lastRun
    }

    func spellingPause(onset:TimeInterval, span:TimeInterval, now:TimeInterval) -> Pause? {
        // After a full acoustic reset, a transient that never started a
        // run can no longer suppress a disagreement. While a new onset is
        // pending, wait for its classification just as for dispatch.
        guard quiet >= 55 || (!started && candidate == nil && quiet > 0) else { return nil }
        return pause(onset:onset,span:span,now:now,ending:runEnd)
    }
    private func pause(onset:TimeInterval, span:TimeInterval, now:TimeInterval,
                       ending:TimeInterval?) -> Pause? {
        guard let lastRun, let lastSlice, let lastActive = ending, onset == lastRun,
              (0...0.18).contains(now-lastSlice),
              (0.2...40).contains(span), lastActive > onset else { return nil }
        let difference = lastActive - onset - span
        // A later spoken clause, missing beginning or media clock drift
        // leaves the regular transcript-tail deadline in charge.
        guard abs(difference) <= 0.6 else { return nil }
        return Pause(time:lastActive, matchesSpeech:(-0.38...0.20).contains(difference),
                     onset:onset,lastSample:lastSlice)
    }

    mutating func sent(oldest:TimeInterval, began:TimeInterval, finished:TimeInterval, depth:Int) {
        samples += 1
        peakAge = max(peakAge, Self.milliseconds(began - oldest))
        peakBridge = max(peakBridge, Self.milliseconds(finished - began))
        peakDepth = max(peakDepth,depth)
    }
    private static func milliseconds(_ t:TimeInterval) -> Int {
        guard t.isFinite else { return 0 }
        return Int((min(300,max(0,t))*1000).rounded())
    }
    mutating func caption(at now:TimeInterval) -> VoiceLog.InputTiming? {
        let sinceVoice = onset.flatMap { first in
            now >= first && now-first <= 12 ? Self.milliseconds(now-first) : nil
        }
        onset = nil
        guard samples > 0 || sinceVoice != nil else { return nil }
        defer { peakAge = 0; peakBridge = 0; peakDepth = 0; samples = 0 }
        return .init(onsetToText:sinceVoice, captureQueue:peakAge, bridge:peakBridge, mediaQueue:peakDepth,
                     hasQueueSample:samples > 0)
    }
}

/// Web Audio is a real-time sink. Keep enough in its clock for one tap
/// period and propagate backpressure instead of scheduling seconds ahead.
struct LiveMediaPace {
    static let maximumRate = 1.16
    static let minimumLeadMS = 4

    /// The age includes the current packet and a partially filled tap.
    /// Leave two full 80 ms sends untouched. The excess controls a
    /// two-second decay time, bounded by the existing playback limit.
    static func playbackRate(age: TimeInterval) -> Double {
        guard age.isFinite, age > 0.16 else { return 1 }
        return min(maximumRate, 1 + (age - 0.16) / 2)
    }

    private var ready:TimeInterval = 0
    private var bridgeBehind = false
    private var scheduledUntil:TimeInterval = 0
    private var jitter:TimeInterval = 0
    private var lastReport:TimeInterval?
    private var stableBuffers = 0
    private var gapDebt:TimeInterval = 0

    /// Predict how late the first sample will play. Submitting early moves
    /// frames from the tap queue to Web Audio without making them younger.
    /// Leave room for a device callback and a render quantum. Never use
    /// the input timestamp alone to speed up a microphone with a fixed lag.
    func recoveryAge(oldest:TimeInterval,at now:TimeInterval) -> TimeInterval {
        guard oldest.isFinite, now.isFinite, oldest <= now else { return 0 }
        let packet = Double(LivePCMQueue.packetMilliseconds)/1000
        let allowance = 2 * packet - 2 * Double(Self.minimumLeadMS)/1000
        let excess = max(0,max(scheduledUntil,now)-oldest-allowance-jitter)
        // Correct the queued lead separately from the timestamp of a
        // device callback. After a gap, let a complete callback refill.
        let buffered = scheduledUntil - now
        guard buffered > 0, jitter < 0.01 else { return excess }
        let reserve = stableBuffers >= 6 && gapDebt < 0.002 ? packet / 2 : packet
        let beyondReserve = buffered - reserve
        // Drain only measured excess. A real underrun gets a reserve
        // immediately. Uninterrupted delivery recovers in small increments.
        let correction = stableBuffers >= 6 ? min(0.10,beyondReserve * 1.4) : min(0.08,beyondReserve)
        return max(excess,0.16 + max(0,correction - gapDebt))
    }

    /// A macOS tap often delivers ~85 ms in one callback. Ship the two
    /// already captured packets together. A short callback is never held
    /// for a second packet, nor do we grow a packet beyond the wire limit.
    func nextPacket(from queue: inout LivePCMQueue, operating: Bool, at now: TimeInterval? = nil) -> Data? {
        let aged = now.map { $0 - queue.oldestSample(at:$0) >= Double(LivePCMQueue.packetMilliseconds) / 1000 } ?? false
        let paired = !operating || queue.count > 3 || ((aged || bridgeBehind) && queue.count >= 2)
        if paired || (aged && operating) { return queue.batch(includingTail:operating && aged) }
        return queue.take()
    }

    mutating func queued(milliseconds:Int, now:TimeInterval, liveBridgeMS:Int? = nil, gapMS:Int = 0) {
        // The browser can schedule ordered buffers more reliably than a
        // main-actor timer. Permit one extra *already captured* pair ahead
        // of the current packet. Never wait for new data to fill that pair.
        let period = LivePCMQueue.packetMilliseconds
        bridgeBehind = (liveBridgeMS ?? 0) >= period
        if gapMS > 0 || bridgeBehind {
            stableBuffers = 0
            gapDebt = max(gapDebt,min(0.075,Double(max(0,gapMS))/1000))
        } else if liveBridgeMS != nil {
            stableBuffers = min(stableBuffers+1,12)
            gapDebt *= 0.8
        }
        let lead = liveBridgeMS.map { 3 * period + min(period/2,max(0,$0)/3) } ?? 105
        // A bridge call that took longer than an entire pair suggests a
        // transient stall. Keep part of that margin for the next callback
        // instead of speeding it up into another gap. It decays with time.
        let overrun = max(0,Double(liveBridgeMS ?? 0)-Double(2*period))
        let interval = max(0,now-(lastReport ?? now))
        jitter = max(jitter * exp(-interval/2),min(Double(period)/2,overrun/3)/1000)
        lastReport = now
        // Depth was sampled inside WebKit. When the main actor is busy,
        // counting the entire return trip as fresh queued audio stalls it
        // a second time. Discount at most one packet, never the whole RTT.
        let elapsed = min(period, max(0,liveBridgeMS ?? 0) / 2)
        let depth = max(0,min(1400,milliseconds)-elapsed)
        scheduledUntil = now + Double(depth)/1000
        ready = now + Double(max(0,depth-lead))/1000
    }
    func delay(at now:TimeInterval) -> Duration {
        .seconds(max(0, ready-now))
    }
}
