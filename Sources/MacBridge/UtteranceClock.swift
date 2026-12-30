import Foundation

/// Short-lived evidence of *local* voice activity. Audio and transcripts are
/// deliberately absent. Completion of an ASR request never creates an onset.
struct UtteranceClock {
    private static let horizon: TimeInterval = 12
    private var runs = [TimeInterval]()
    private var anchor: (media: Int, local: TimeInterval)?
    // The remote media clock can advance faster than the microphone clock.
    // Use the lower envelope of arrival offsets to track that change. A late
    // packet cannot advance a local onset or make the next run eligible.
    private var floor: TimeInterval?
    private var lags = [TimeInterval]()

    private mutating func observeMedia(_ media: Int, now: TimeInterval) {
        let offset = now - Double(media) / 1_000
        floor = min(offset, floor ?? offset)
    }

    private var medianLag: TimeInterval {
        guard !lags.isEmpty else { return 0 }
        let sorted = lags.sorted()
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }

    mutating func observed(at first: TimeInterval) {
        guard first.isFinite, first >= 0, first > (runs.last ?? -.infinity) else { return }
        runs.removeAll { first - $0 > Self.horizon }
        runs.append(first)
    }

    /// Match each new turn at most once. Older captions may be arriving
    /// while the next turn is already in the capture buffer. A server offset
    /// can disambiguate runs, but cannot create or move local time evidence.
    mutating func claim(mediaMS: Int?, now: TimeInterval) -> TimeInterval? {
        guard now.isFinite, now >= 0, mediaMS.map({ $0 >= 0 }) ?? true else { return nil }
        runs.removeAll { now - $0 > Self.horizon }
        if let mediaMS {
            if let anchor, mediaMS <= anchor.media { return nil }
            observeMedia(mediaMS, now: now)
        }
        guard let earliest = runs.first, earliest <= now else { return nil }
        var index = 0
        if let anchor, let mediaMS, let floor {
            let gap = Double(mediaMS - anchor.media) / 1_000
            let quiet = LiveInputTiming.resetSeconds
            guard gap >= quiet / LiveMediaPace.maximumRate else { return nil }
            let direct = anchor.local + gap
            let calibrated = Double(mediaMS) / 1_000 + floor - medianLag
            // A missed pause must not leave the clock permanently stuck.
            // Require a single real onset, reject ambiguity between nearby
            // runs, and never extend the forward tolerance of the old clock.
            var selected: Int?
            for (i, run) in runs.enumerated() where run <= now && run - direct < quiet / 2 {
                let residual = abs(calibrated - run)
                // On two adjacent bursts the late first caption might land
                // almost alongside its successor. Trust the short local
                // interval over a still uncalibrated delivery-time floor.
                guard residual < quiet * 2 / 3 ||
                        (abs(direct - run) < quiet / 2 && (residual < quiet || gap < 3 * quiet)) else { continue }
                guard selected == nil else { return nil }
                selected = i
            }
            guard let selected else {
                if calibrated > now + quiet || calibrated < earliest - Self.horizon {
                    self.anchor = nil
                    self.floor = nil
                    lags.removeAll(keepingCapacity: true)
                    runs.removeAll { $0 <= now }
                }
                return nil
            }
            index = selected
        }
        let began = runs[index]
        runs.removeFirst(index + 1)
        if let mediaMS, let floor {
            anchor = (mediaMS, began)
            lags.append(floor + Double(mediaMS) / 1_000 - began)
            if lags.count > 7 { lags.removeFirst() }
        }
        return began
    }
}
