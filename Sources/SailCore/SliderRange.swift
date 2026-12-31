import Foundation

/// Only the user's complete, independent request supplies the quantity and the
/// control family. A planner point is a locator, never a value or authorization.
package struct SliderRangeRequest: Equatable, Sendable {
    package enum Kind: Sendable { case playback, volume, brightness }
    package enum Target: Equatable, Sendable { case fraction(Double), seconds(Double) }
    package let kind: Kind
    package let target: Target

    init?(_ goal: String) {
        let latest = RequestContinuity.latest(goal)
        guard latest.count <= 120, !Boundary.sensitive(latest) else { return nil }
        let text = latest.normalized.trimmingCharacters(in: CharacterSet(charactersIn:"，,。.!！"))
        let prefix = #"(?:然后|接着|再|请你?|麻烦你?|帮我|给我|你|现在|可以|能不能|一下|把|将|这个|那个|当前|正在播放的|视频的?|播放器的?|音乐的?|这段|这条|的|,|，){0,12}"#
        let named = #"(播放进度条?|进度条?|播放位置|播放时间|时间轴|音量条?|亮度条?|滑动条|滑块|滑杆)"#
        let verb = #"(?:给我)?(?:弄|拉|拖动?|拖拽|移动?|调节?|调整|设(?:置)?|跳转?|快进|点|点击|划|滑)(?:一下)?(?:到|至|成|为)"#
        let ending = #"(.{1,22}?)(?:的?位置|那里|处|吧|啊|一下|去){0,3}"#
        let match = text.captures(prefix + named + "(?:的?滑块|的?滑杆|给我)?" + verb + ending)
            ?? text.captures(prefix + #"(视频|电影|音乐)"# + verb + ending)
            ?? text.captures(#"(?:please)?(?:set|move|drag|seek)(?:the)?(volume|brightness|progressbar|playback|timeline|video)to(.{1,18})"#)
        guard let match else { return nil }
        let name = match[1], value = match[2]
        if name.hasAny(["音量","volume"]) { kind = .volume }
        else if name.hasAny(["亮度","brightness"]) { kind = .brightness }
        else if name.hasAny(["滑动条","滑块","滑杆"]) { return nil }
        else { kind = .playback }
        if ["中间","正中间","中间点","一半","正中","中央","中心","middle","themiddle","half","二分之一"].contains(value) {
            target = .fraction(0.5)
        } else if let found = value.captures(#"(\d{1,3}(?:\.\d{1,3})?)%"#),
                  let n = Double(found[1]), n <= 100 {
            target = .fraction(n / 100)
        } else if let found = value.captures(#"百分之([零一二两三四五六七八九十百0-9]{1,3})"#),
                  let n = found[1] == "一百" ? 100 : Commands.count(found[1]), n <= 100 {
            target = .fraction(Double(n) / 100)
        } else if kind == .playback, let time = Self.time(value) {
            target = .seconds(time)
        } else { return nil }
    }

    /// A later clause may own the next step only once its predecessor was
    /// actually issued. A proposed or merely observed opening is insufficient.
    static func ready(_ goal: String, delivered: String) -> Bool {
        let normalized = goal.replacingOccurrences(of:"\n补充意见 ",with:LiveRevision.additionSeparator)
        guard let end = normalized.range(of:LiveRevision.additionSeparator,options:.backwards) else { return true }
        let prior = String(normalized[..<end.lowerBound]).trimmed
        let previous = delivered.replacingOccurrences(of:"\n补充意见 ",with:LiveRevision.additionSeparator).trimmed
        return !prior.isEmpty && (previous == prior || previous == normalized)
    }

    static func time(_ value: String) -> Double? {
        if let parts = value.captures(#"(?:(\d{1,2}):)?(\d{1,3}):([0-5]\d)"#),
           let minutes = Int(parts[2]), let seconds = Int(parts[3]), parts[1].isEmpty || minutes < 60 {
            return Double((Int(parts[1]) ?? 0) * 3600 + minutes * 60 + seconds)
        }
        if let parts = value.captures(#"(?:(\d{1,3})分(?:钟)?)?(?:(\d{1,5})(?:秒钟?|s))?"#),
           !value.isEmpty, let seconds = Int(parts[2].isEmpty ? "0" : parts[2]),
           parts[1].isEmpty || seconds < 60 {
            return Double((Int(parts[1]) ?? 0) * 60 + seconds)
        }
        return nil
    }

    package func matches(_ label: String) -> Bool {
        let words = label.normalized
        guard !Boundary.sensitive(words), !Self.obstruction(words) else { return false }
        let volume = words.hasAny(["音量","volume","音效","静音","mute"])
        let brightness = words.hasAny(["亮度","brightness"])
        let playback = words.hasAny(["进度","播放位置","播放时间","时间轴","时间线","seek","scrub",
                                     "timeline","playback","playhead","position","progress","elapsedtime"])
        switch kind {
        case .playback: return playback && !volume && !brightness
        case .volume: return volume && !playback && !brightness
        case .brightness: return brightness && !volume && !playback
        }
    }

    package static func obstruction(_ label: String) -> Bool {
        label.hasAny(["广告","缓冲","预览","加载进度","下载","上传","advertisement","skipad","buffer","preview","download","upload"])
    }

    func verify(_ item: PlanItem, proposed: Snapshot, current: Snapshot) throws {
        try Boundary().validate(item.action)
        guard current.canKeepCue(from: proposed), current.sameRangeWindow(as: proposed),
              !item.needsPermission, !item.requiresMenuPress, !item.requiresNativePress,
              item.destinationWindow == nil, !item.reuseLinkTab, item.browserNavigation == nil,
              !Boundary.sensitive(item.reason), !Boundary.sensitive(item.target ?? ""),
              let hint = item.action.point, let bounds = current.windowBounds,
              bounds.contains(current.monitor.position(hint)) else {
            throw SailError("无法确认原来的窗口、页面或调节目标，未操作滑杆。")
        }
        switch item.action {
        case .click(_, .single), .hover: break
        case .drag(_, let end) where bounds.contains(current.monitor.position(end)): break
        default: throw SailError("只允许对已核实的滑杆进行一次调节。")
        }
    }
}

extension Snapshot {
    package func sameRangeWindow(as old: Snapshot) -> Bool {
        monitor == old.monitor && monitors == old.monitors && focus.sameWindow(as:old.focus)
            && !focus.isDesktop && !focus.secure && !old.focus.secure && focus.process > 0
            && focus.window != 0 && focus.launched != nil && !focus.bundle.isEmpty && !Boundary.restricted(focus.bundle)
            && windowBounds != nil && windowBounds == old.windowBounds && browserTitleID == old.browserTitleID
            && (!BrowserNavigation.supports(focus.bundle) || browserTitleID != nil)
    }
}

/// AX units can be percentages, seconds, or an arbitrary numerical interval.
/// Never infer seconds from AXMaxValue, nor a click offset from the window.
package struct SliderRangeScale: Equatable, Sendable {
    package let low, high, value: Double
    package let step, duration: Double?

    package init?(_ low: Double, _ high: Double, _ value: Double, step: Double? = nil, duration: Double? = nil) {
        guard low.isFinite, high.isFinite, high > low, (high - low).isFinite, (low...high).contains(value),
              step.map({ $0 > 0 && $0 <= high - low && ((high - low) / $0).isFinite }) ?? true,
              duration.map({ $0.isFinite && $0 > 0 }) ?? true else { return nil }
        self.low = low
        self.high = high
        self.value = value
        self.step = step
        self.duration = duration
    }

    package var fraction: Double { (value - low) / (high - low) }

    package func desired(_ request: SliderRangeRequest) -> Double? {
        let ratio: Double
        switch request.target {
        case .fraction(let amount): ratio = amount
        case .seconds(let time):
            guard let duration, time <= duration else { return nil }
            ratio = time / duration
        }
        let span = high - low
        guard let step else { return low + ratio * span }
        let ticks = min((span / step).rounded(.down), (ratio * span / step).rounded())
        return low + ticks * step
    }

    package func verifies(_ target: Double, elapsed: TimeInterval = 0, advancing: Bool = false) -> Bool {
        guard (low...high).contains(target), elapsed.isFinite, elapsed >= 0 else { return false }
        let span = high - low
        let drift = advancing ? duration.map { min(elapsed, 2) / $0 } ?? 0 : 0
        let tolerance = step.map { min(0.000001, $0 / span / 10) } ?? min(0.01, duration.map { 1 / $0 } ?? 0.01)
        let error = (value - target) / span
        return error >= -tolerance - 1e-9 && error <= tolerance + drift + 1e-9
    }
}

/// A known read-only display is never upgraded to an adjustable control.
/// Reuse the same decision for both a native indicator and a measured knob.
package enum SliderRangeOperation: Equatable, Sendable {
    case already
    case set(Double)
    case drag(CGPoint, CGPoint)

    package init?(request: SliderRangeRequest, scale: SliderRangeScale, writable: Bool,
                  track: SliderRangeTrack?, visual: Bool) {
        guard let desired = scale.desired(request) else { return nil }
        if scale.verifies(desired) { self = .already }
        else if writable && !visual && (request.kind != .playback || track == nil) { self = .set(desired) }
        else if let track, !visual || abs(scale.fraction-0.5) > 0.01 {
            let end = track.point(at:(desired-scale.low)/(scale.high-scale.low))
            guard end != track.thumb else { return nil }
            self = .drag(track.thumb,end)
        } else { return nil }
    }
}

package enum SliderRangeResult: Sendable {
    case already, set, dragged, unchanged, unknown
    var verified: Bool { self == .already || self == .set || self == .dragged }
    var detail: String {
        switch self {
        case .already: "当前值已在目标范围内，未再调节。"
        case .set: "已设置滑杆并读回目标值。"
        case .dragged: "已从滑块拖到目标并核实读数。"
        case .unchanged: "已尝试调节，读数没有变化，已停止重复输入。"
        case .unknown: "已尝试调节，未能核实目标值，未重复输入。"
        }
    }
}

@MainActor package protocol SliderRangeSurface: AnyObject {
    func adjustRange(_ request: SliderRangeRequest, hint: SailAction, in scene: Snapshot,
                     current: @escaping @MainActor () -> Bool) async throws -> SliderRangeResult
}
