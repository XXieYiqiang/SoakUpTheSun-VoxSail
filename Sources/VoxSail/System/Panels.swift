import AppKit
import MacBridge
import SailCore
import SwiftUI

final class HaloPanel: NSPanel {
    var permitsFocus = false
    override var canBecomeKey: Bool { permitsFocus }
    override var canBecomeMain: Bool { false }

    init(drawOnly: Bool) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = !drawOnly
        ignoresMouseEvents = drawOnly
        isMovableByWindowBackground = !drawOnly
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + (drawOnly ? 0 : 1))
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        animationBehavior = .none
        sharingType = .none
    }
}

@MainActor final class Panels {
    private unowned let studio: Studio
    private var layers = [UInt32: HaloPanel]()
    private let panel = HaloPanel(drawOnly: false)
    private var ui: NSHostingView<FloatingDock>?
    private var kind: FloatKind?
    private var anchor: UInt32?
    private var expiry: Task<Void, Never>?
    private var lastEnded: UUID?
    private var minimized = false
    private var liveCursor: LiveCursor?
    private var updating = false
    private var previousFrame = CGRect.zero
    private struct LayerSettings: Equatable {
        let frame: CGRect
        let avoid: CGRect?
        let indicators: Bool
        let diameter: Double
        let hertz: Int
    }
    private var layerSettings = [UInt32: LayerSettings]()
    private var captionLayouts = [UInt32: InkLayoutCache]()
    private let dismiss = HaloPanel(drawOnly:false)
    private var proximity:Task<Void,Never>?
    private var hovered:OverlayItem?
    private var captions:[(item:OverlayItem,region:CGRect,button:CGRect)] = []
    private var captionKey:[UInt32:CaptionLayout] = [:]
    private struct CaptionLayout: Equatable {
        let screen:CGRect
        let avoid:CGRect?
        let items:[OverlayItem]
        let words:[Patch]
    }

    init(_ studio: Studio) {
        self.studio = studio
        panel.title = "声帆悬浮栏"
        dismiss.title = "关闭标注"
        dismiss.isMovableByWindowBackground = false
        dismiss.hasShadow = false
        dismiss.contentView = NSHostingView(rootView: Button {
            [weak self] in self?.closeCaption()
        } label: {
            Image(systemName:"xmark.circle.fill").font(.system(size:19,weight:.medium))
                .symbolRenderingMode(.palette).foregroundStyle(.white,.black.opacity(0.75))
                .frame(width:22,height:22).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("关闭这条标注"))
        studio.desk?.covered = { [weak self] point in self?.covers(point) == true }
        studio.human.usesPanel = { [weak self] point in self?.covers(point) == true }
    }
    func covers(_ point: CGPoint) -> Bool {
        guard panel.isVisible || dismiss.isVisible else { return false }
        for screen in NSScreen.screens {
            guard let id = screen.quartzID else { continue }
            let monitor = Monitor(id: id, label: "", bounds: CGDisplayBounds(id))
            if monitor.bounds.contains(point) {
                let here = PanelGeometry.windowPoint(monitor.normalized(point),screen:screen.frame)
                return (panel.isVisible && panel.frame.contains(here)) || (dismiss.isVisible && dismiss.frame.contains(here))
            }
        }
        return false
    }

    private var presentation: FloatKind? {
        if studio.dashboardVisible { return nil }
        if studio.call.active { return .live }
        let nav = studio.nav
        let speech = studio.voice
        if studio.composer { return .composer }
        if studio.editingMarks && !nav.ink.visible.isEmpty { return .edit }
        if speech.live && (!speech.continuous || !speech.draft.isEmpty) { return .voice }
        if nav.phase.active || studio.preparing { return .working }
        if !studio.notice.isEmpty && !studio.hiddenFeedback { return .answer }
        if nav.phase != .ready && !minimized && !studio.hiddenFeedback { return .answer }
        if !nav.ink.visible.isEmpty && !studio.hiddenFeedback { return .marks }
        if speech.continuous { return .standby }
        return nil
    }

    func update() {
        guard !updating else { return }
        updating = true
        defer { updating = false }
        let nav = studio.nav
        if nav.phase.active || studio.preparing || studio.composer {
            expiry?.cancel()
            expiry = nil
            minimized = false
        } else if let trip = nav.trip, trip.ended != nil, lastEnded != trip.id {
            lastEnded = trip.id
            minimized = false
            expiry?.cancel()
            if nav.phase == .finished && nav.status.count < 150 && nav.page == nil {
                expiry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(8)) } catch { return }
                    guard let self, self.studio.nav.trip?.id == trip.id else { return }
                    self.minimized = true
                    self.update()
                }
            }
        }
        let main = NSScreen.main ?? NSScreen.screens.first
        let underPointer = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
        let desired =
            studio.call.monitor?.id ?? nav.checkpoint?.monitor.id ?? nav.pointer?.monitor.id ?? nav.monitor?.id
            ?? studio.preferences.selectedDisplay
        let display =
            studio.composer || studio.voice.live && !nav.phase.active
            ? underPointer ?? main : NSScreen.screens.first(where: { $0.quartzID == desired }) ?? underPointer ?? main
        if let mode = presentation, let screen = display {
            present(mode, on: screen)
        } else {
            panel.orderOut(nil)
            kind = nil
            ui = nil
            panel.contentView = nil
            previousFrame = .zero
        }
        updateLayers()
        updateCursor()
    }

    private func updateCursor() {
        let call = studio.call
        guard call.state == .sharing, call.operating, studio.assistsLocally,
              studio.preferences.mode == .automatic, studio.preferences.showIndicators,
              let monitor = call.monitor, let screen = NSScreen.corresponding(to: monitor) else {
            endCursor()
            return
        }
        let size = CGFloat(studio.preferences.flow.pointerDiameter) + 12
        if let liveCursor, liveCursor.session == call.sessionID, liveCursor.display == monitor,
           liveCursor.diameter == size { return }
        endCursor()
        let cursor = LiveCursor(session: call.sessionID, display: monitor, screen: screen, diameter: size)
        liveCursor = cursor
        studio.desk?.cursorFeedback = { [weak cursor] event in
            DispatchQueue.main.async { [weak cursor] in cursor?.receive(event) }
        }
    }

    private func endCursor() {
        guard let liveCursor else { return }
        studio.desk?.cursorFeedback = nil
        liveCursor.close()
        self.liveCursor = nil
    }

    private func present(_ mode: FloatKind, on screen: NSScreen) {
        let changed = kind != mode || anchor != screen.quartzID
        if changed || ui == nil {
            if panel.isKeyWindow { panel.orderOut(nil) }
            panel.permitsFocus = mode.takesFocus
            let root = FloatingDock(studio: studio, nav: studio.nav, voice: studio.voice, kind: mode)
            let view = NSHostingView(rootView: root)
            view.sizingOptions = [.intrinsicContentSize]
            panel.contentView = view
            ui = view
            kind = mode
            anchor = screen.quartzID
        }
        guard let ui else { return }
        ui.layoutSubtreeIfNeeded()
        let measured = ui.fittingSize
        let size = CGSize(
            width: mode.width, height: max(42, min(screen.visibleFrame.height - 34, ceil(measured.height))))
        let avoid = studio.nav.ink.visible.filter { !$0.hidden && $0.monitor.id == anchor }.map(\.pin.area.center)
        var targets = [Spot]()
        if let point = studio.nav.pointer ?? studio.nav.speechTarget, point.monitor.id == anchor {
            targets.append(point.position)
        }
        if case .drag(_, let end) = studio.nav.checkpoint?.item.action { targets.append(end) }
        let frame = PanelGeometry.place(
            size: size, visible: screen.visibleFrame, screen: screen.frame,
            avoid: avoid, offset: mode == .standby ? 2 : 0, targets: targets)
        // The user can move the dock without changing our last proposed frame.
        let obstructs = targets.contains { panel.frame.contains(PanelGeometry.windowPoint($0, screen: screen.frame)) }
        if changed || frame != previousFrame || !panel.isVisible || (obstructs && panel.frame != frame) {
            panel.setFrame(frame, display: true)
            previousFrame = frame
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
        if changed && mode.takesFocus { panel.makeKey() }
        if changed {
            DispatchQueue.main.async { [weak self] in self?.update() }
        }
    }

    private func updateLayers() {
        let nav = studio.nav
        let drawing = studio.preferences.showIndicators || nav.phase == .approval || nav.phase == .guiding
        var ids = Set(nav.ink.visible.filter({ !$0.hidden }).map(\.monitor.id))
        ids.formUnion(nav.provisional.map(\.monitor.id))
        if let target = nav.pointer, drawing { ids.insert(target.monitor.id) }
        if let target = nav.speechTarget { ids.insert(target.monitor.id) }
        if studio.dashboardVisible { ids.removeAll() }
        let visible = Set(NSScreen.screens.compactMap(\.quartzID))
        ids.formIntersection(visible)
        for id in Array(layers.keys) where !ids.contains(id) {
            layers.removeValue(forKey: id)?.orderOut(nil)
            layerSettings.removeValue(forKey: id)
            captionLayouts.removeValue(forKey: id)
        }
        var layout:[UInt32:CaptionLayout] = [:]
        for screen in NSScreen.screens {
            guard let id = screen.quartzID, ids.contains(id) else { continue }
            let avoid =
                panel.isVisible && screen.frame.intersects(panel.frame)
                ? PanelGeometry.localRect(panel.frame, screen: screen.frame) : nil
            if !nav.phase.active && !studio.preparing && !studio.composer {
                let items = nav.ink.visible.filter { !$0.hidden && $0.monitor.id == id && !$0.pin.caption.isEmpty }
                if !items.isEmpty {
                    layout[id] = CaptionLayout(screen:screen.frame,avoid:avoid,items:items,words:nav.textRegions[id] ?? [])
                }
            }
            let window = layers[id] ?? HaloPanel(drawOnly: true)
            let settings = LayerSettings(frame: screen.frame, avoid: avoid, indicators: drawing,
                                         diameter: Double(studio.preferences.flow.pointerDiameter),
                                         hertz: screen.maximumFramesPerSecond)
            if layers[id] == nil || layerSettings[id] != settings {
                let layer = InkLayer(
                    nav: nav, screenID: id, showPointer: drawing,
                    diameter: settings.diameter, avoid: avoid, displayRate: settings.hertz)
                if let host = window.contentView as? NSHostingView<InkLayer> {
                    host.rootView = layer
                } else {
                    let host = NSHostingView(rootView: layer)
                    host.sizingOptions = []
                    window.contentView = host
                }
                window.setFrame(screen.frame, display: true)
                window.title = "声帆标注"
                layerSettings[id] = settings
                layers[id] = window
            }
            if !window.isVisible { window.orderFrontRegardless() }
            if window.isVisible && window.screen?.quartzID == id && window.contentView != nil {
                nav.overlayMounted(on:id)
            }
        }
        if captionKey != layout { updateCaptions(layout) }
    }

    // The full-screen layer stays click-through. A separate, non-key 22 pt
    // panel exists only beside an idle caption while the user hovers there.
    private func updateCaptions(_ layout:[UInt32:CaptionLayout]) {
        captionKey = layout
        proximity?.cancel()
        proximity = nil
        dismiss.orderOut(nil)
        hovered = nil
        captions.removeAll()
        captionLayouts = captionLayouts.filter { layout[$0.key] != nil }
        for (id, config) in layout {
            let frame = config.screen
            let bounds = CGRect(origin:.zero,size:frame.size)
            let cache = captionLayouts[id] ?? InkLayoutCache()
            captionLayouts[id] = cache
            let drawings = cache.layout(config.items, bounds: bounds, words: config.words, avoid: config.avoid)
            for (item, mark) in zip(config.items, drawings) {
                guard let box = mark.captionBox else { continue }
                let area = CGRect(x:frame.minX+box.minX,y:frame.maxY-box.maxY,width:box.width,height:box.height)
                let button = PanelGeometry.captionClose(box,screen:frame)
                captions.append((item,area.union(button).insetBy(dx:-6,dy:-6),button))
            }
        }
        if captions.isEmpty { return }
        proximity = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(85)) } catch { return }
                guard let self else { return }
                showCaptionClose()
            }
        }
    }
    private func showCaptionClose() {
        guard !studio.nav.phase.active, !studio.preparing, !studio.dashboardVisible,
              let target = captions.last(where:{ $0.region.contains(NSEvent.mouseLocation) }),
              !panel.isVisible || !target.button.intersects(panel.frame) else {
            if dismiss.isVisible { dismiss.orderOut(nil) }
            hovered = nil
            return
        }
        guard hovered != target.item || !dismiss.isVisible else { return }
        hovered = target.item
        dismiss.setFrame(target.button,display:true)
        dismiss.orderFrontRegardless()
    }
    private func closeCaption() {
        guard let hovered, !studio.nav.phase.active, studio.nav.ink.visible.contains(hovered) else { return }
        dismiss.orderOut(nil)
        studio.nav.clearInk(hovered.id)
    }

    func closeAll() {
        endCursor()
        updateCaptions([:])
        expiry?.cancel()
        panel.orderOut(nil)
        for window in layers.values { window.orderOut(nil) }
        layers.removeAll()
        layerSettings.removeAll()
        ui = nil
    }
}
