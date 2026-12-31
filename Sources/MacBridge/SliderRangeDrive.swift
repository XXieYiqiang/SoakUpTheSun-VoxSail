import ApplicationServices
import Foundation
import SailCore

/// There is exactly one possible value-changing input per request. In particular
/// a failed or timed-out AX write is read back and never retried as a click.
@MainActor struct SliderRangeDrive {
    let request: SliderRangeRequest
    let scene: Snapshot
    private(set) var hint: CGPoint
    let hover: Bool
    let origin: CGPoint
    let driver: InputDriver
    let speed: Pace
    let ready: @MainActor (CGPoint) -> Bool
    let capture: @MainActor () async throws -> Snapshot

    private func check(_ points: [CGPoint], pointer: CGPoint? = nil) throws {
        try Task.checkCancellation()
        let rows = SystemView.windows(browser:scene.focus.process)
        let (front, rect) = SystemView.current(visibleWindows:rows)
        guard front.sameWindow(as:scene.focus), !front.secure, rect == scene.windowBounds,
              scene.monitors == SystemView.monitors(),
              SystemView.browserTitleID(of:front,in:rows) == scene.browserTitleID else {
            throw SailError("显示器、窗口或页面已变化，已停止滑杆操作。")
        }
        for point in points {
            guard ready(point), rect?.contains(point) == true, scene.monitor.bounds.contains(point),
                  SystemView.eventWindow(at:point) == front.window else { throw SailError("滑杆被遮挡或已失去输入权限。") }
            try SystemView.validateOwner(at:point,windows:rows,expected:front,hitTest:SystemView.eventWindow)
        }
        if let pointer {
            let mouse = SystemView.mouse
            guard hypot(pointer.x-mouse.x,pointer.y-mouse.y) < 2.5 else { throw SailError("你已接管鼠标，已停止调节。") }
        }
        try Task.checkCancellation()
    }

    private struct Reading {
        let control: SliderRangeControl
        let scale: SliderRangeScale
        let track: SliderRangeTrack?
        let clock: SliderRangeClock?
        var visual: Bool { control.scale == nil }
    }

    private func read(_ frame: Snapshot, matching prior: Reading? = nil, after: Bool = false) async throws -> Reading? {
        guard frame.sameRangeWindow(as:scene) else { throw SailError("无法确认原播放器所在的窗口和页面。") }
        let clock = try SliderRangeClock.read(in:frame,around:hint)
        if let old = prior?.clock {
            guard let clock, old.duration == clock.duration,
                  abs(clock.box.midX-old.box.midX) < 14, abs(clock.box.midY-old.box.midY) < 6 else {
                throw SailError("播放时间或总时长已无法核对。")
            }
        }
        let hit = try SliderRangeControl.hit(hint,request:request,in:frame,clock:clock)
        if let prior, !hit.same(as:prior.control) { throw SailError("滑杆、所属面板或控件状态已经改变。") }
        if let scale = hit.scale {
            return Reading(control:hit,scale:scale,track:hit.track,clock:clock)
        }
        guard let clock, let image = frame.image, let rect = frame.windowBounds else { return nil }
        let point = hint
        let scan = hover && hit.area.contains(CGPoint(x:clock.box.midX,y:clock.box.midY))
        let track = await Task.detached(priority:.userInitiated) { () -> SliderRangeTrack? in
            guard let raster = Luma(image:image,maxSide:4096) else { return nil }
            return SliderRangeTrack.visual(in:raster,monitor:frame.monitor,window:rect,hint:point,clock:clock,
                                           previous:prior?.track,revealedByHover:scan)
        }.value
        try Task.checkCancellation()
        guard let track, let scale = SliderRangeScale(0,clock.duration,clock.elapsed,duration:clock.duration),
              hit.area.contains(track.thumb), hit.area.contains(track.start), hit.area.contains(track.end) else { return nil }
        if !after, let prior, let old = prior.track {
            guard old.sameRail(as:track), hypot(old.thumb.x-track.thumb.x,old.thumb.y-track.thumb.y) <= 3 else {
                throw SailError("滑块已离开原位置，未按下鼠标。")
            }
        }
        return Reading(control:hit,scale:scale,track:track,clock:clock)
    }

    func run() async throws -> SliderRangeResult {
        try check([hint],pointer:origin)
        var drive = self
        var mouse = origin
        var reading = try await drive.acquire(scene, pointer: mouse)
        if reading == nil {
            // Hover once and reacquire. It is never a delivery receipt.
            try check([hint],pointer:origin)
            try await driver.apply(.hover(scene.monitor.normalized(hint)),on:scene.monitor,speed:speed,
                keepCursor:true,guardInput:{ try check([hint],pointer:origin) },progress:{ _ in })
            mouse = hint
            try await Task.sleep(for:.milliseconds(110))
            try check([hint],pointer:mouse)
            let frame = try await capture()
            reading = try await drive.acquire(frame, pointer: mouse)
        }
        guard let initial = reading else {
            throw SailError("未找到唯一可调的滑杆，未按下鼠标。")
        }
        return try await drive.apply(initial, from: mouse)
    }

    private mutating func acquire(_ frame: Snapshot, pointer: CGPoint) async throws -> Reading? {
        guard frame.sameRangeWindow(as: scene) else { throw SailError("播放器窗口已变化，未操作滑杆。") }
        switch SliderRangeControl.playbackTarget(near: hint, request: request, in: frame) {
        case .original: break
        case .reveal:
            // Keep the existing pixel-based path for visible custom controls.
            if try SliderRangeClock.read(in: frame, around: hint) == nil { return nil }
        case .rail(let point):
            try check([hint, point], pointer: pointer)
            hint = point
        }
        return try await read(frame)
    }

    private func apply(_ initial: Reading, from pointer: CGPoint) async throws -> SliderRangeResult {
        var mouse = pointer
        guard let desired = initial.scale.desired(request) else {
            throw SailError("未找到唯一可调的滑杆，或无法核实播放时长。未按下鼠标。")
        }
        let control = initial.control
        guard let operation = SliderRangeOperation(request:request,scale:initial.scale,writable:control.writable,
                                                  track:initial.track,visual:initial.visual) else {
            throw SailError("无法确认滑杆的实际滑块、方向或可达端点，未拖动。")
        }
        var issued = false
        do {
            switch operation {
            case .already:
                guard let second = try await read(capture(),matching:initial), second.scale.verifies(desired) else {
                    throw SailError("滑杆当前值已变化，未能核实目标。")
                }
                try check([hint],pointer:mouse)
                return .already
            case .set:
                let before = mouse
                try await driver.apply(.click(scene.monitor.normalized(hint),.single),on:scene.monitor,speed:speed,
                    native:{ checkLease in
                        let fresh = try SliderRangeControl.hit(hint,request:request,in:scene,clock:initial.clock)
                        guard control.same(as:fresh), fresh.writable, let value = fresh.scale,
                              value.desired(request) == desired else { throw SailError("无法核实原可写滑杆。") }
                        try checkLease()
                        if value.verifies(desired) { return true }
                        try InputMoment.current?.checkAdmission()
                        InputMoment.current?.note(.control)
                        issued = true
                        _ = AXUIElementSetAttributeValue(fresh.node,kAXValueAttribute as CFString,NSNumber(value:desired))
                        return true
                    },keepCursor:true,guardInput:{ try check([hint],pointer:before) },progress:{ _ in })
                if !issued { return .already }
            case .drag(let start,let end):
                guard let track = initial.track else { throw SailError("无法核实滑块。") }
                let points = [hint,start,end]
                try check(points,pointer:mouse)
                let drag = SailAction.drag(scene.monitor.normalized(start),scene.monitor.normalized(end))
                try await driver.apply(drag,on:scene.monitor,speed:speed,keepCursor:true,
                    beforeDrag:{ point in
                        guard let fresh = try await read(capture(),matching:initial), let next = fresh.track,
                              next.sameRail(as:track), hypot(next.thumb.x-point.x,next.thumb.y-point.y) <= 2.5,
                              fresh.scale.desired(request) == desired else {
                            throw SailError("滑块已淡出或位置已变化，未按下鼠标。")
                        }
                        for p in [start,end] {
                            let hit = try SliderRangeControl.hit(p,request:request,in:scene,clock:fresh.clock)
                            guard control.same(as:hit) else { throw SailError("拖动路径已被其他控件遮挡。") }
                        }
                        try check(points,pointer:point)
                    },guardInput:{ try check(points) },progress:{ _ in })
                issued = true
                mouse = end
            }
            let began = ContinuousClock.now
            var result = SliderRangeResult.unknown
            for delay in [45,130,260] {
                try await Task.sleep(for:.milliseconds(delay))
                try check([hint],pointer:mouse)
                guard let actual = try await read(capture(),matching:initial,after:true) else { return .unknown }
                try check([hint],pointer:mouse)
                let elapsed = Double(LatencyTrace.ms(since:began))/1000
                guard actual.scale.duration == initial.scale.duration else { return .unknown }
                if actual.scale.verifies(desired,elapsed:elapsed,advancing:request.kind == .playback) {
                    if case .set = operation { return .set }
                    return .dragged
                }
                result = actual.scale.value == initial.scale.value ? .unchanged : .unknown
            }
            return result
        } catch {
            // InputDriver releases a pending button even when the guard throws.
            if issued || InputMoment.current?.first != nil { return .unknown }
            throw error
        }
    }
}
