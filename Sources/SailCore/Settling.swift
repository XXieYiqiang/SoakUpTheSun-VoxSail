import Foundation

/// A cached stream cannot certify an early return. The surface must be able
/// to request a capture explicitly, with the same cancellation checks.
@MainActor package protocol SettlingSurface: WorkSurface {
    func observeFreshImage(displayID: UInt32?) async throws -> Snapshot
}

/// Only a planning read can use the active media feed. A proposal does
/// not grant input permission or serve as evidence of an action's effect.
@MainActor package protocol PlanningSurface: WorkSurface {
    func observePlanningImage(displayID:UInt32) async throws -> Snapshot
}

/// Learn two different quantities: when the first response arrived, and
/// how long a redraw could pause before moving again. Neither proves success.
private struct ResponseEstimate {
    var onset: TimeInterval
    var gap: TimeInterval

    mutating func update(onset sample: TimeInterval, gap observed: TimeInterval) {
        onset += (sample - onset) * 0.5
        // A slow redraw invalidates an optimistic gap immediately.
        gap = max(observed, (gap + observed) / 2)
    }
}

struct SettlingHistory {
    private struct Owner: Equatable {
        let run: UUID
        let screen: UInt32
        let process: Int32
        let launched: Date?
        let bundle: String
    }

    private var owner: Owner?
    private var window: UInt32?
    private var samples: [SettlingTrial.Kind: ResponseEstimate] = [:]

    // Launch and URL dispatch already wait for the front app in the driver.
    // Only time successful dispatches. Never request a picture just to train.
    private var activationRun: UUID?
    private var activationScreen: UInt32?
    private var activationTimes: [SettlingTrial.Kind: TimeInterval] = [:]
    private var lastActivation: SettlingTrial.Kind?

    private static func enabled(_ policy: NavigationPolicy) -> Bool {
        policy.runsDirectly && policy.pace != .gentle && policy.cadence.adaptiveSettling
            && policy.cadence.pipeline && policy.cadence.fps > 0
    }

    mutating func dispatched(_ action: SailAction, in scene: Snapshot, run: UUID,
                             policy: NavigationPolicy, elapsed: TimeInterval) {
        lastActivation = nil
        guard action.opensApplication, Self.enabled(policy), !scene.focus.secure,
              !Boundary.restricted(scene.focus.bundle), elapsed.isFinite, elapsed > 0,
              let kind = SettlingTrial.Kind(action) else { return }
        if activationRun != run || activationScreen != scene.monitor.id {
            activationRun = run
            activationScreen = scene.monitor.id
            activationTimes.removeAll(keepingCapacity: true)
        }
        let sample = min(elapsed, policy.cadence.detector.deadline)
        activationTimes[kind] = ((activationTimes[kind] ?? sample) + sample) / 2
        lastActivation = kind
        // A new foreground recipient cannot inherit an old click estimate.
        owner = nil
        samples.removeAll(keepingCapacity: true)
    }

    func activationInterval(run: UUID, in frame: Snapshot, policy: NavigationPolicy) -> TimeInterval? {
        guard Self.enabled(policy), activationRun == run, activationScreen == frame.monitor.id,
              !frame.focus.secure, !Boundary.restricted(frame.focus.bundle), let lastActivation else { return nil }
        return activationTimes[lastActivation]
    }

    /// Compatibility entry point for callers requesting an early proof.
    mutating func begin(run: UUID, in scene: Snapshot, action: SailAction, policy: NavigationPolicy) -> SettlingTrial? {
        guard SettlingTrial.canShorten(action) else { return nil }
        return track(run: run, in: scene, action: action, policy: policy)
    }

    /// A timing-only trial may adjust the sampling interval while the full
    /// detector runs. Only a small allowlist may ask for a fresh early proof.
    mutating func track(run: UUID, in scene: Snapshot, action: SailAction, policy: NavigationPolicy,
                        destination: UInt32? = nil) -> SettlingTrial? {
        guard Self.enabled(policy), let kind = SettlingTrial.Kind(action), !action.opensApplication,
              scene.focus.window != 0, !scene.focus.isDesktop, !scene.focus.secure,
              !Boundary.restricted(scene.focus.bundle), let sample = scene.sample,
              sample.width >= 64, sample.height >= 48 else { return nil }
        let identity = Owner(run: run, screen: scene.monitor.id, process: scene.focus.process,
                             launched: scene.focus.launched, bundle: scene.focus.bundle)
        if owner != identity {
            owner = identity
            samples.removeAll(keepingCapacity: true)
        } else if window != scene.focus.window {
            // Switching between siblings has its own timing. All estimates
            // that can shorten a check remain bound to one window.
            let sibling = samples[.windowSwitch]
            samples.removeAll(keepingCapacity: true)
            samples[.windowSwitch] = sibling
        }
        window = scene.focus.window
        let target: Patch?
        switch kind {
        case .input:
            guard scene.stableEditor(for: action, since: scene),
                  case .bounds(let rect) = scene.focus.editorArea else { return nil }
            let origin = scene.monitor.normalized(rect.origin)
            target = Patch(origin.x, origin.y, rect.width / scene.monitor.bounds.width,
                           rect.height / scene.monitor.bounds.height)
        case .windowSwitch:
            guard let destination, destination != 0, destination != scene.focus.window else { return nil }
            target = nil
        case .scroll:
            // A scroll point chooses the receiver. A fixed header may stay
            // under the cursor while the document below it moves.
            target = nil
        default:
            target = action.point.map {
                Patch(around: $0, width: min(0.4, 100 / scene.monitor.bounds.width),
                      height: min(0.4, 64 / scene.monitor.bounds.height))
            }
        }
        guard target?.valid != false else { return nil }
        let prior = samples[kind]
        return SettlingTrial(kind: kind, timing: policy.cadence, previous: prior?.gap, onset: prior?.onset,
                             shorten: SettlingTrial.canShorten(action), target: target, destination: destination)
    }

    mutating func finish(_ trial: SettlingTrial, reachedDeadline: Bool = false) {
        guard !reachedDeadline, let gap = trial.measuredInterval, let first = trial.firstResponse else {
            samples[trial.kind] = nil
            return
        }
        var estimate = samples[trial.kind] ?? ResponseEstimate(onset: first, gap: gap)
        estimate.update(onset: first, gap: gap)
        samples[trial.kind] = estimate
    }
}

struct SettlingTrial {
    enum Kind: CaseIterable {
        case click, navigation, launch, windowSwitch, scroll, input

        init?(_ action: SailAction) {
            switch action {
            case .click(_, .single): self = .click
            case .scroll: self = .scroll
            case .launch: self = .launch
            case .otherWindow: self = .windowSwitch
            case .text: self = .input
            case .visit, .webSearch: self = .navigation
            case .key(let chord):
                guard Self.arrow(chord) || ["command+leftbracket", "command+rightbracket",
                    "control+tab", "control+shift+tab"].contains(chord.description) else { return nil }
                self = .navigation
            default: return nil
            }
        }

        static func arrow(_ chord: Chord) -> Bool {
            chord.modifiers.isEmpty && ["up", "down", "left", "right", "home", "end", "pageup", "pagedown"].contains(chord.key)
        }
    }

    static func canShorten(_ action: SailAction) -> Bool {
        switch action {
        case .click(_, .single), .scroll: true
        case .key(let chord): Kind.arrow(chord)
        default: false
        }
    }

    let kind: Kind
    let target: Patch?
    private let destination: UInt32?
    private let frame: TimeInterval
    private let quiet: TimeInterval
    private let deadline: TimeInterval
    private let expected: TimeInterval
    private let onset: TimeInterval?
    private var lastUpdate: TimeInterval?
    private var shortenable: Bool
    private var hasTargetResponse = false
    private var widespread = false
    private var quietFrames = 0
    private(set) var firstResponse: TimeInterval?
    private(set) var measuredInterval: TimeInterval?

    init(kind: Kind, timing: Cadence, previous: TimeInterval?, onset: TimeInterval? = nil,
         shorten: Bool = true, target: Patch? = nil, destination: UInt32? = nil) {
        self.kind = kind
        self.target = target
        self.destination = destination
        self.onset = onset
        frame = 1 / Double(max(1, timing.fps))
        quiet = timing.detector.quiet
        deadline = timing.detector.deadline
        expected = previous ?? max(3 * frame, quiet * 2 / 3)
        shortenable = shorten && (kind == .click || kind == .scroll || kind == .navigation)
    }

    mutating func moved(at elapsed: TimeInterval) {
        guard elapsed.isFinite, elapsed >= 0, elapsed >= (lastUpdate ?? 0) else { return }
        let gap = elapsed - (lastUpdate ?? 0)
        if firstResponse == nil { firstResponse = elapsed }
        lastUpdate = elapsed
        quietFrames = 0
        measuredInterval = min(quiet, max(measuredInterval ?? 0, 2 * frame, quiet / 2, gap + frame))
    }

    /// Reject identity changes even if the screen looks identical. The one
    /// exception is a verified sibling transition, which can never finish early.
    mutating func observe(_ signal: FrameResponse, current: Snapshot, previous: Snapshot,
                          original: Snapshot, elapsed: TimeInterval) -> Bool {
        guard !current.focus.secure, !current.focus.isDesktop,
              current.monitor == original.monitor, current.monitors == original.monitors,
              current.sample?.width == original.sample?.width, current.sample?.height == original.sample?.height,
              current.taken >= previous.taken else { return false }
        if kind == .windowSwitch {
            guard current.focus.process == original.focus.process, current.focus.bundle == original.focus.bundle,
                  current.focus.launched == original.focus.launched else { return false }
            if current.focus.window == original.focus.window { return firstResponse == nil }
            guard current.focus.window == destination,
                  firstResponse == nil || current.canKeepCue(from: previous) else { return false }
        } else {
            guard current.canKeepCue(from: original),
                  kind != .input || current.focus.editorArea == original.focus.editorArea else { return false }
            if current.browserTitleID != original.browserTitleID { shortenable = false }
        }
        if current.taken == previous.taken { return !signal.changed && !signal.targetMoved }
        widespread = signal.broad
        if signal.targetMoved { hasTargetResponse = true }
        if signal.changed || signal.targetMoved {
            // The target's own response must be seen before training on it.
            // Distant motion still resets the detector's quiet interval.
            if target == nil || hasTargetResponse { moved(at: elapsed) }
        } else {
            quietFrames = min(2, quietFrames + 1)
        }
        return true
    }

    /// Predict the next useful sample, keeping the existing upper bound.
    /// A broad transition gets a full tick. Once motion becomes local, catch
    /// the end of the redraw promptly. Back off on cached or quiet frames.
    func pollMilliseconds(elapsed: TimeInterval, limit: Int) -> Int {
        let tick = max(17, Int((frame * 1_000).rounded(.down)))
        guard limit > tick, !widespread, quietFrames < 2 else { return limit }
        if let lastUpdate {
            let next = lastUpdate + max(frame, (measuredInterval ?? expected) / 2)
            guard elapsed < next else { return limit }
            return min(limit, max(tick, Int(((next - elapsed) * 1_000).rounded(.up))))
        }
        guard let onset, elapsed < onset else { return limit }
        return min(limit, max(tick, Int(((onset - elapsed) * 1_000).rounded(.up))))
    }

    var confirmationTime: TimeInterval? {
        guard shortenable, let lastUpdate, let measuredInterval else { return nil }
        let interval = max(expected, measuredInterval)
        guard interval + frame < quiet, lastUpdate + interval + frame < deadline else { return nil }
        return lastUpdate + interval
    }

    func confirms(_ current: Snapshot, after original: Snapshot, action: SailAction, elapsed: TimeInterval) -> Bool {
        guard Self.canShorten(action), Kind(action) == kind,
              let due = confirmationTime, elapsed >= due, elapsed < deadline, current.taken > original.taken,
              current.canKeepCue(from: original), current.browserTitleID == original.browserTitleID,
              let fresh = current.sample, let before = original.sample,
              fresh.width == before.width, fresh.height == before.height,
              current.significantlyDiffers(from: original) else { return false }
        if case .click(let point, _) = action {
            return point.valid && current.changed(near: point, from: original)
        }
        return true
    }
}

/// Every sleep competes with the same hard deadline. Rounding up avoids a
/// zero-delay spin in the small interval before a confirmation is due.
struct SettlingDelay {
    let milliseconds: Int
    let confirm: Bool

    init(elapsed: TimeInterval, intervalMS: Int, deadline: TimeInterval, trial: SettlingTrial?) {
        guard elapsed.isFinite, elapsed >= 0, deadline.isFinite, elapsed < deadline else {
            milliseconds = 0
            confirm = false
            return
        }
        let limit = max(0, intervalMS)
        let pause = trial?.pollMilliseconds(elapsed: elapsed, limit: limit) ?? limit
        let next = min(deadline, elapsed + Double(pause) / 1_000)
        if let due = trial?.confirmationTime, due <= next, due < deadline {
            milliseconds = max(0, Int(((due - elapsed) * 1_000).rounded(.up)))
            confirm = true
        } else {
            milliseconds = min(pause, Int((min(5, deadline - elapsed) * 1_000).rounded(.up)))
            confirm = false
        }
    }
}

/// State for a single post-action wait. The ordinary detector and the editor
/// detector always advance independently of the optional timing estimate.
struct SettlingMonitor {
    private var standard: Stillness
    private var focus: Stillness
    private var recurring = ReactionMotion()
    private(set) var trial: SettlingTrial?
    private let direct: Bool
    private let responsive: Bool
    private var checkingFocus = false
    private(set) var reachedDeadline = false
    let deadline: TimeInterval

    init(_ timing: Cadence, direct: Bool, responsive: Bool, trial: SettlingTrial?, budget: TimeInterval? = nil) {
        self.direct = direct
        self.responsive = responsive
        self.trial = trial
        standard = timing.detector
        deadline = min(standard.deadline, max(0, budget ?? standard.deadline))
        focus = Stillness(minimum: min(0.150, standard.minimum), quiet: min(0.050, standard.quiet),
                          deadline: min(0.400, deadline))
    }

    mutating func ready(_ current: Snapshot, previous: Snapshot, original: Snapshot,
                        action: SailAction?, elapsed: TimeInterval, checkFocus: Bool, fresh: Bool) -> Bool {
        reachedDeadline = elapsed >= deadline
        if reachedDeadline { return true }
        let response = FrameResponse(current, after: previous, sensitive: responsive, target: trial?.target,
                                     editing: trial?.kind == .input)
        let moved = direct ? recurring.changed(current, from: previous, moved: response.changed) : response.changed
        let retained = trial?.observe(response, current: current, previous: previous,
                                      original: original, elapsed: elapsed)
        if (response.changed && !moved) || retained == false {
            // Recurring animation and identity changes carry no timing evidence.
            trial = nil
        }
        let sameField = current.focus.field == previous.focus.field
        let focused = focus.ready(after: elapsed, moved: moved || !sameField)
        checkingFocus = checkFocus && !focused
        if checkFocus, focused, sameField, !current.focus.secure,
           current.focus.sameWindow(as: original.focus), current.windowBounds == original.windowBounds { return true }
        if standard.ready(after: elapsed, moved: moved) { return true }
        guard fresh else { return false }
        if !moved, !response.targetMoved, current.taken > previous.taken,
           let action, trial?.confirms(current, after: original, action: action, elapsed: elapsed) == true { return true }
        // One explicit fresh capture per action. A miss falls back to ordinary
        // detection, without forcing more captures during a transition.
        trial = nil
        return false
    }

    func interval(elapsed: TimeInterval, tick: Int) -> Int {
        let normal = standard.waitMilliseconds(elapsed: elapsed, interval: tick)
        guard checkingFocus else { return normal }
        return min(normal, focus.waitMilliseconds(elapsed: elapsed, interval: tick))
    }
}
