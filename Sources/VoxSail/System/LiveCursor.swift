import AppKit
import QuartzCore
import MacBridge
import SailCore

/// Belongs to the call, not to an individual plan. This view never moves the
/// mouse. A real move updates the location immediately, leaving a short trail
/// behind the pointer. Native control activation gets a separate target pulse.
@MainActor final class LiveCursor {
    let session: UUID
    let display: Monitor
    let diameter: CGFloat
    private let panel = HaloPanel(drawOnly: true)
    private let canvas = CALayer()
    private let marker = CALayer()
    private var last: CGPoint?
    private var monitors: [Any] = []
    private var enabled = true
    private let blue = NSColor(srgbRed: 0.11, green: 0.36, blue: 0.99, alpha: 1)
    private let mint = NSColor(srgbRed: 0.0, green: 0.70, blue: 0.62, alpha: 1)

    init(session: UUID, display: Monitor, screen: NSScreen, diameter: CGFloat) {
        self.session = session
        self.display = display
        self.diameter = diameter
        let bounds = CGRect(origin: .zero, size: screen.frame.size)
        panel.title = "声帆鼠标位置"
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        panel.setFrame(screen.frame, display: false)
        let host = NSView(frame: bounds)
        host.wantsLayer = true
        host.setAccessibilityElement(false)
        panel.contentView = host
        canvas.frame = bounds
        canvas.contentsScale = screen.backingScaleFactor
        host.layer?.addSublayer(canvas)
        marker.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        marker.cornerRadius = diameter / 2
        marker.borderWidth = 4.5
        marker.borderColor = NSColor.white.cgColor
        marker.shadowColor = NSColor.black.cgColor
        marker.shadowOpacity = 0.4
        marker.shadowRadius = 2.5
        marker.shadowOffset = .zero
        let rim = CALayer()
        rim.frame = marker.bounds.insetBy(dx: 1, dy: 1)
        rim.cornerRadius = diameter / 2 - 1
        rim.borderWidth = 2.5
        rim.borderColor = blue.cgColor
        marker.addSublayer(rim)
        canvas.addSublayer(marker)
        follow(SystemView.mouse, trail: false)
        panel.orderFrontRegardless()

        // Observe motion only while shown. No key, audio or screen capture.
        // Driver events are supplied directly, even if AppKit coalesces them.
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let observe: (NSEvent) -> Void = { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.enabled, let cg = event.cgEvent,
                      !CursorFeedback.postedByDriver(cg) else { return }
                self.follow(cg.location, trail: false)
            }
        }
        if let observer = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: observe) { monitors.append(observer) }
        if let observer = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { event in
            observe(event)
            return event
        }) { monitors.append(observer) }
    }

    func close() {
        enabled = false
        for observer in monitors { NSEvent.removeMonitor(observer) }
        monitors.removeAll()
        panel.orderOut(nil)
        canvas.removeFromSuperlayer()
    }

    private func local(_ point: CGPoint) -> CGPoint? {
        guard display.bounds.contains(point) else { return nil }
        return PanelGeometry.windowPoint(display.normalized(point), screen: canvas.bounds)
    }

    func receive(_ event: CursorFeedback) {
        guard enabled else { return }
        switch event {
        case .moved(let point): follow(point, trail: true)
        case .pressed(let point), .scrolled(let point):
            follow(point, trail: false)
            pulse(point, color: blue)
        case .activated(let point): pulse(point, color: mint)
        }
    }

    private func follow(_ point: CGPoint, trail: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let next = local(point) else {
            last = nil
            marker.isHidden = true
            return
        }
        marker.isHidden = false
        marker.position = next
        defer { last = next }
        guard trail, let last, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let dx = next.x - last.x, dy = next.y - last.y
        let length = hypot(dx, dy)
        guard length >= 1 else { return }
        let path = CAGradientLayer()
        path.bounds = CGRect(x: 0, y: 0, width: length + 1, height: 3.5)
        path.anchorPoint = CGPoint(x: 0, y: 0.5)
        path.position = last
        path.setAffineTransform(CGAffineTransform(rotationAngle: atan2(dy, dx)))
        path.startPoint = CGPoint(x: 0, y: 0.5)
        path.endPoint = CGPoint(x: 1, y: 0.5)
        path.colors = [mint.withAlphaComponent(length > 45 ? 0.28 : 0.9).cgColor, blue.cgColor]
        path.cornerRadius = 1.75
        path.borderColor = NSColor.white.withAlphaComponent(0.8).cgColor
        path.borderWidth = 0.55
        fade(path, duration: 0.56)
    }

    private func pulse(_ point: CGPoint, color: NSColor) {
        guard let point = local(point) else { return }
        let ring = CALayer()
        let size = diameter + 12
        ring.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        ring.position = point
        ring.cornerRadius = size / 2
        ring.borderWidth = 3
        ring.borderColor = color.cgColor
        ring.backgroundColor = color.withAlphaComponent(0.13).cgColor
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let expansion = CABasicAnimation(keyPath: "transform.scale")
            expansion.fromValue = 0.72
            expansion.toValue = 1.55
            expansion.duration = 0.42
            expansion.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ring.add(expansion, forKey: "pulse")
        }
        fade(ring, duration: 0.42)
    }

    private func fade(_ layer: CALayer, duration: CFTimeInterval) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak layer] in layer?.removeFromSuperlayer() }
        layer.opacity = 0
        canvas.insertSublayer(layer, below: marker)
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1, 0.95, 0]
        fade.keyTimes = [0, 0.32, 1]
        fade.duration = duration
        layer.add(fade, forKey: "fade")
        CATransaction.commit()
    }
}
