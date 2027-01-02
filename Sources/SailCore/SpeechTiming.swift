import Foundation

/// Keep the recording clock separate from packet arrival. A punctuation-only
/// packet can acknowledge silence already spent on the same spelling, but a
/// burst of delayed packets cannot manufacture that silence.
package struct SpeechCadence {
    // Upper bound for unkeyed speech. A late keyed score retains its own
    // source and is governed separately by the conversation lifetime.
    package static let associationLimit = Duration.milliseconds(2500)
    private var intervals = [Int]()
    private var voice: (end: Int, arrival: ContinuousClock.Instant)?
    private var silence = Duration.zero
    private var lastWord: ContinuousClock.Instant?
    private var voiced = Duration.zero
    private var revised = false
    private var longestDelivery = Duration.zero

    // A missing transcript packet is not a microphone pause. Bound the
    // extra wait to one speech review and forget it on the next breath.
    var payloadInterval: Duration {
        let allowance = min(argumentInterval, LiveOperator.handoffWait / 2)
        return min(.milliseconds(1500), max(SpeechRechecks.quiet, longestDelivery + allowance))
    }

    mutating func append(start: Int?, end: Int?, at now: ContinuousClock.Instant,
                         boundary: Bool, punctuation: Bool) {
        if boundary { self = SpeechCadence() }
        silence = .zero
        if punctuation {
            if let voice, let start, start > voice.end, start - voice.end <= SpeechRechecks.quietMS {
                silence = max(.zero, min(.milliseconds(start - voice.end), voice.arrival.duration(to:now)))
            }
            return
        }
        revised = lastWord != nil
        lastWord = now
        if let start, let end, end > start {
            let duration = end - max(start,voice?.end ?? start)
            if duration > 0 {
                voiced = min(LiveOperator.handoffWait, voiced + .milliseconds(min(duration,SpeechRechecks.quietMS)))
            }
        }
        guard let end else {
            voice = nil
            intervals.removeAll(keepingCapacity:true)
            return
        }
        if let voice, let start, end > voice.end, start >= voice.end,
           start - voice.end <= SpeechRechecks.quietMS {
            longestDelivery = max(longestDelivery, voice.arrival.duration(to:now))
        }
        if let voice, end > voice.end, end - voice.end <= SpeechRechecks.quietMS {
            if intervals.count == 5 { intervals.removeFirst() }
            intervals.append(end - voice.end)
        }
        voice = (end, now)
    }

    // A lexical argument arriving in packets needs a brief gap of its
    // own. Its deadline must not govern the first independent action.
    var argumentInterval: Duration {
        let middle = intervals.isEmpty ? 200 : intervals.sorted()[intervals.count/2]
        return .milliseconds(min(420, max(190, middle + middle / 3)))
    }

    func rechecks(terminal: Bool) -> SpeechRechecks {
        SpeechRechecks(intervals:intervals, terminal:terminal, silence:silence)
    }

    func speechExpiry(for relation: SpeechDecision.Relation) -> ContinuousClock.Instant? {
        guard let lastWord else { return nil }
        let review = rechecks(terminal:false)
        let budget: Duration
        switch relation {
        case .answer:
            // The pending question already identifies the subject.
            budget = SpeechRechecks.quiet + LiveOperator.handoffWait
        case .request, .continuation:
            let extra = revised || relation == .continuation ? voiced : .zero
            budget = review.followUp + LiveOperator.handoffWait + extra
        }
        return lastWord.advanced(by:min(Self.associationLimit,budget))
    }
}

/// The ordinary review and the utterance boundary are unchanged. ScreenCall
/// rechecks permission against the current revision when the early timer fires.
package struct SpeechRechecks: Sendable, Equatable {
    package static let continuation = PlanCoordinator.Policy().maximum
    static let quietMS = 900
    package static let quiet = Duration.milliseconds(quietMS)
    package static let first = Duration.milliseconds(700)
    package let early: Duration?
    package let followUp: Duration

    package init(intervals: [Int] = [], terminal: Bool = false, silence: Duration = .zero) {
        let latest = Duration.milliseconds(1500)
        guard !intervals.isEmpty else {
            early = terminal && silence > .zero ? max(.zero, Self.first - silence) : nil
            followUp = latest
            return
        }
        // Slow recent revisions need breathing room even when earlier
        // syllables were quick. Ignore transport jitter and caption timestamps.
        let typical = intervals.sorted()[intervals.count / 2]
        let gap = Duration.milliseconds(max(typical, intervals.last ?? typical))
        let allowance = max(LiveOperator.handoffWait / 2, gap * 2)
        let firstLook = max(LiveOperator.handoffWait, allowance)
        early = terminal && firstLook < Self.first ? max(.zero, firstLook - silence) : nil
        followUp = min(latest, Self.quiet + allowance)
    }
}

/// A short series of valid, on-time replies from one kind of delegation.
/// Cold starts and timeouts always get the full window. No transcript, event
/// identifiers or screen data are retained in the estimate.
struct HandoffPace {
    private var replies = [Duration]()
    private static let sampleCount = 4

    mutating func record(_ duration: Duration) {
        guard duration > .zero, duration < LiveOperator.handoffWait else { return }
        if replies.count == Self.sampleCount { replies.removeFirst() }
        replies.append(duration)
    }

    mutating func missed() { replies.removeAll(keepingCapacity:true) }

    var allowance: Duration {
        let maximum = LiveOperator.handoffWait
        guard replies.count == Self.sampleCount, let high = replies.max(), let low = replies.min() else {
            return maximum
        }
        // Leave at least half the original window, plus enough headroom for
        // the slowest recent reply to vary by the observed spread.
        return min(maximum, max(maximum / 2, high + max(high / 2, high - low)))
    }
}
