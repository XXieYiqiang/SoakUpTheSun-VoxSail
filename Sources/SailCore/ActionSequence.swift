import CoreGraphics
import Foundation

extension Proposal {
    /// A compact plan can cover a keypad or an edit within one window. Switching displays,
    /// launching another app, asking a question and waiting for a new view require a new round.
    func checkSequence(prefix: Bool = false) throws {
        let least = prefix ? 1 : 2
        guard sequence, after == .observe, (least...12).contains(instructions.count) else {
            throw ProposalError("连续操作需给出同一窗口内的 2 到 12 个步骤，完成后再观察。")
        }
        var characters = 0
        for (index, step) in instructions.enumerated() {
            switch step {
            case .locate(let name, .click):
                guard !name.trimmed.isEmpty, name.count <= 140 else { throw ProposalError("请提供可定位的按钮文字。") }
            case .direct(let item):
                switch item.action {
                case .click, .modifiedClick, .key, .hover, .scroll, .drag, .hold: break
                case .awaitChange where !prefix && index == instructions.count - 1: break
                case .ask, .handoff:
                    guard !prefix, item.passiveWait, index == instructions.count - 1 else {
                        throw ProposalError("等待用户应放在最后一步。")
                    }
                case .text(let text):
                    characters += text.count
                    guard characters <= 12_000 else { throw ProposalError("连续输入的内容太长。") }
                case .pause(let ms) where index > 0 && index < (prefix ? 11 : instructions.count - 1)
                    && (0...3000).contains(ms): break
                default: throw ProposalError("连续操作只允许在同一个窗口输入键鼠动作，中间可短暂停顿。")
                }
            default: throw ProposalError("连续操作遇到了不可执行的步骤。")
            }
        }
    }
}

extension Snapshot {
    fileprivate func canContinueSequence(from original: Snapshot, after previous: Snapshot) -> Bool {
        !focus.secure && !Boundary.restricted(focus.bundle)
            && monitor == original.monitor && monitors == original.monitors
            && focus.sameWindow(as: original.focus) && focus.sameWindow(as: previous.focus)
    }

    // Pixel-only preflight can reuse a word only if its entire box still
    // matches. The wider label search and whole-image checks have their own
    // bounds and must not use this small-box allowance.
    private func unchangedPixels(from proposed: Snapshot, pointerRegion: Bool = false, in areas: Patch...) -> Bool {
        guard let old = proposed.image, let image, old.width == image.width, old.height == image.height else {
            return false
        }
        return areas.allSatisfy { area in
            // A pointer neighborhood can be tall on portrait or Retina
            // captures. Keep the same allocation ceiling as a word box
            // without treating every neighborhood as a horizontal word.
            guard let before = old.part(area), before.width <= 720,
                  before.height <= (pointerRegion ? 720 : 220), before.width * before.height <= 720 * 220,
                  let after = image.part(area), after.width == before.width, after.height == before.height,
                  let bytes = before.rgbaBytes() else { return false }
            return bytes == after.rgbaBytes()
        }
    }

    fileprivate func controlLabels(near point: Spot) -> [WordBox] {
        let area = Patch(around: point, width: 0.115, height: 0.065)
        return words.filter { $0.area.contains(point) || area.contains($0.area.center) }
    }

    /// Menu titles sit above the window. A large square around one title
    /// includes unrelated page content. This smaller witness is only valid
    /// for a native menu press, never for a raw mouse event.
    func stableMenuTitle(_ item:PlanItem, from old:Snapshot) -> Bool {
        guard case .click(let point,.single) = item.action, point.valid, !item.needsPermission,
              item.destinationWindow == nil, item.browserNavigation == nil, item.replyPin == nil,
              !item.reuseLinkTab, !focus.isDesktop, focus.window != 0, canKeepCue(from:old),
              browserTitleID == old.browserTitleID, let bounds = windowBounds,
              monitor.bounds.width > 0, monitor.bounds.height > 0 else { return false }
        let pos = monitor.position(point)
        guard pos.y < bounds.minY, pos.y - monitor.bounds.minY < 44 else { return false }
        let patch = Patch(around:point,width:36/monitor.bounds.width,height:14/monitor.bounds.height)
        guard patch.valid, let cut = image?.part(patch), let tile = Luma(image:cut,maxSide:64),
              let low = tile.pixels.min(), let high = tile.pixels.max(), Int(high)-Int(low) >= 36
        else { return false }
        return unchangedPixels(from:old,in:patch)
    }

    /// A context menu can also use a pixel-identical central patch on the
    /// same named page. Never transfer a point
    /// across tabs, displays or a change of input owner.
    func tracksForegroundPoint(_ item:PlanItem, from old:Snapshot) -> Bool {
        guard !item.needsPermission, item.replyPin == nil, item.browserNavigation == nil,
              item.destinationWindow == nil, let point = item.action.point, point.valid,
              canKeepCue(from:old), focus.window != 0, !focus.isDesktop,
              otherWindow == old.otherWindow, browserTitleID == old.browserTitleID,
              !BrowserNavigation.supports(focus.bundle) || browserTitleID != nil,
              let bounds = windowBounds, bounds.contains(monitor.position(point)) else { return false }
        switch item.action {
        case .hover:
            return item.target == nil
        case .click(_, .secondary):
            // Moving page content just below the tab strip must not veto
            // a context click on unchanged text. Require actual detail.
            let core = monitor.pointerArea(at:point,width:52)
            guard BrowserNavigation.supports(focus.bundle), browserTitleID != nil,
                  bounds.contains(core.rect(in:monitor.bounds)), let center = sample?.cropped(to:core),
                  let low = center.pixels.min(), let high = center.pixels.max(),
                  Int(high) - Int(low) >= 30 else { return false }
            return unchangedPixels(from:old,pointerRegion:true,in:core)
        case .click(_, .single) where item.requiresNativePress:
            guard let name = item.target, let hit = ClickAlignment.exactHit(name,in:old),
                  hit.action == item.action, hit.target == name, alternateReading == nil,
                  let word = old.words.first(where:{ $0.area.center == point && $0.text.trimmed == name }),
                  words.isEmpty || ClickAlignment.exactHit(name,in:self)?.action == item.action
            else { return false }
            return unchangedPixels(from:old,in:word.area)
        default: return false
        }
    }

    /// An exact, newly admitted revision can survive a small animation
    /// elsewhere on the page. Compare the actual target at full resolution.
    /// This is proposal reuse only; the driver still captures and validates
    /// the destination before sending a single event.
    func keepsRevisionTarget(_ plan:Proposal, from old:Snapshot) -> Bool {
        guard !plan.sequence, plan.instructions.count == 1,
              case .direct(let item) = plan.instructions[0],
              !item.needsPermission, item.replyPin == nil, item.destinationWindow == nil else { return false }
        if case .key = item.action { return applicationRecipient(item,since:old) }
        let focusing = StepContinuity.reusableFocus(plan.instructions[0])
        guard item.target == nil || focusing else { return false }
        if case .hover = item.action { return tracksForegroundPoint(item,from:old) }
        guard canKeepCue(from:old), focus.window != 0, !focus.isDesktop, !old.focus.isDesktop,
              browserTitleID == old.browserTitleID, otherWindow == old.otherWindow,
              let sample, let prior = old.sample, focusing || sample.difference(from:prior) < 0.03 else { return false }
        switch item.action {
        case .click(let point, .single) where point.valid:
            let area = Patch(around:point, width:max(0.16, 120 / monitor.bounds.width),
                             height:max(0.12, 80 / monitor.bounds.height))
            return area.valid && unchangedPixels(from:old,pointerRegion:true,in:area)
        case .text:
            guard stableEditor(for:item.action,since:old), case .bounds(let box) = focus.editorArea else { return false }
            let origin = monitor.normalized(box.origin)
            let area = Patch(origin.x,origin.y,box.width / monitor.bounds.width,box.height / monitor.bounds.height)
            return area.valid && unchangedPixels(from:old,in:area)
        default: return false
        }
    }

    /// Only a fully decoded, single pointer action has a local target that
    /// can be proved unchanged while the surrounding view moves. An answer,
    /// a draft still streaming or a sequence depends on the whole scene.
    func matchesForecast(from old: Snapshot, completed: Proposal?) -> Bool {
        guard canKeepCue(from:old), browserTitleID == old.browserTitleID,
              otherWindow == old.otherWindow else { return false }
        if !significantlyDiffers(from:old) { return true }
        guard let completed, completed.after == .observe,
              case .direct(let item) = completed.instructions.first,
              !Boundary.sensitive(item.reason), let point = item.action.point, point.valid,
              let bounds = windowBounds, bounds.contains(monitor.position(point)),
              !BrowserNavigation.supports(focus.bundle) || browserTitleID != nil else { return false }
        switch item.action {
        case .click(_, .single), .hover:
            return keepsRevisionTarget(completed,from:old) && !changed(near:point,from:old)
        default: return false
        }
    }

    /// Measure distance to the sampled cell in Quartz points. Coarse
    /// captures can add at most half the pointing tolerance on either axis.
    func nearbyControl(_ first: Spot, _ second: Spot, proposed: Snapshot? = nil) -> Bool {
        guard first.valid, second.valid, !monitor.bounds.isEmpty else { return false }
        let a = monitor.position(first), b = monitor.position(second)
        let tolerance: CGFloat = 12
        func offset(_ distance: CGFloat, span: CGFloat, cells: Int?) -> CGFloat {
            let pitch = span / CGFloat(max(1, min(1000, cells ?? 1000)))
            return max(0, abs(distance) - min(tolerance, pitch) / 2)
        }
        let dx = offset(a.x - b.x, span: monitor.bounds.width, cells: image?.width ?? sample?.width)
        let dy = offset(a.y - b.y, span: monitor.bounds.height, cells: image?.height ?? sample?.height)
        guard hypot(dx, dy) <= tolerance else { return false }
        // Adjacent small keys can be closer than a pointer's hit slop.
        // Distinguish them only on two unambiguous, disjoint readings.
        if let left = controlWord(at: first), let right = controlWord(at: second) {
            return left.area.rect(in: monitor.bounds).intersects(right.area.rect(in: monitor.bounds))
        }
        // Dispatch preflight often captures pixels only. Distinguish dense
        // keys from the proposed OCR only while both boxes are identical.
        guard words.isEmpty, alternateReading == nil, let proposed, ReceiptTarget(proposed).matchesView(self),
              let left = proposed.controlWord(at: first), let right = proposed.controlWord(at: second),
              !left.area.rect(in: monitor.bounds).intersects(right.area.rect(in: monitor.bounds)) else { return true }
        return !unchangedPixels(from: proposed, in: left.area, right.area)
    }

    func controlWord(at point: Spot) -> WordBox? {
        guard alternateReading == nil else { return nil }
        var hit: WordBox?
        for word in words where word.area.contains(point) {
            guard hit == nil, word.area.valid, !word.requiresReview, !word.text.trimmed.isEmpty else { return nil }
            hit = word
        }
        return hit
    }
}

struct ActionSequence: Sendable {
    let original: Snapshot
    var latest: Snapshot
    var count = 0
    private struct Visit: Sendable {
        let point: Spot
        let step: Int
        let settled: Luma?

        // Retain just the local response, never a screen image per step.
        static func sample(at point: Spot, in scene: Snapshot) -> Luma? {
            guard !scene.monitor.bounds.isEmpty else { return nil }
            let area = scene.monitor.pointerArea(at: point)
            if let image = scene.image?.part(area) { return Luma(image: image, maxSide: 128) }
            return scene.sample?.cropped(to: area)
        }
    }
    private var touched = [Visit]()
    private var namedPresses = [String]()
    init(_ scene: Snapshot) {
        original = scene
        latest = scene
    }

    mutating func delivered(_ result: Snapshot, at point: Spot? = nil, item: PlanItem? = nil) {
        count += 1
        latest = result
        if let item, namedPresses.count == count - 1, let name = nameOfPress(item) {
            namedPresses.append(name)
        }
        if let point, point.valid {
            touched.append(Visit(point: point, step: count, settled: Visit.sample(at: point, in: result)))
        }
    }

    private func lastVisit(to point: Spot) -> Visit? {
        touched.last { original.nearbyControl($0.point, point) }
    }

    func revisits(_ point: Spot, including current: Spot? = nil) -> Bool {
        if let current, original.nearbyControl(current, point) { return true }
        return lastVisit(to: point) != nil
    }

    private func nameOfPress(_ item: PlanItem) -> String? {
        guard case .click(let point, .single) = item.action, !item.needsPermission,
              let word = original.controlWord(at: point) else { return nil }
        let name = word.text.normalized
        guard (1...32).contains(name.count), name.allSatisfy({ $0.isLetter || $0.isNumber }),
              item.target == nil || item.target?.normalized == name,
              !Boundary.sensitive(name), original.words.lazy.filter({ $0.text.normalized == name }).prefix(2).count == 1
        else { return nil }
        return name
    }

    /// A return is intentional only at the corresponding ordinal in the
    /// user's own list. Never infer it from the planner's reason or from a
    /// later mention of the same name in an unrelated clause.
    func requestedReturn(_ item: PlanItem, goal: String, proposed: Snapshot?) -> Bool {
        guard namedPresses.count == count, count > 0, goal.utf8.count <= 1800,
              let name = nameOfPress(item), namedPresses.contains(name),
              case .click(let point, _) = item.action, let proposed,
              ReceiptTarget(original).matchesView(proposed),
              proposed.controlWord(at: point)?.text.normalized == name,
              !Boundary.sensitive(goal), !LocalIntent.isAsideOrRefusal(goal) else { return false }
        let prefix = namedPresses + [name]
        if let buttons = NumberButtons(goal: goal, labels: original.words, receipts: []) {
            return buttons.order.starts(with: prefix)
        }
        let text = goal.normalized.trimmingCharacters(in: CharacterSet(charactersIn: "。！!."))
        guard let list = text.captures(#"(?:请帮我|帮我|请)?(?:先|依次|按顺序)?(?:点击|点按|按下|按|点)(.+)"#)?[1]
        else { return false }
        let separated = list.replacingOccurrences(
            of: #"[、,，]?(?:然后|接着|最后|之后)?(?:再次|再)?(?:点击|点按|按下|按|点)"#,
            with: "、", options: .regularExpression)
        let order = separated.components(separatedBy: CharacterSet(charactersIn: "、,，")).map { $0.unquoted }
        return order.starts(with: prefix) && order.count <= 12
            && order.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber } }
    }

    private func unchangedTarget(_ point: Spot, in scene: Snapshot) -> Bool {
        guard scene.windowBounds == original.windowBounds else { return false }
        guard let visit = lastVisit(to: point)
        else { return !scene.changed(near:point,from:original) }
        // A→B→A must agree both with the last stable screen and with A's
        // own response. B's settled screen alone cannot certify a new A.
        guard scene.windowBounds == latest.windowBounds,
              !scene.changed(near: point, from: latest) else { return false }
        if visit.step != count {
            guard let prior = visit.settled, let now = Visit.sample(at: visit.point, in: scene),
                  now.difference(from: prior, threshold: 26) <= 0.014 else { return false }
        }
        let old = original.controlWord(at: point), new = scene.controlWord(at: point)
        if let old, let new {
            return old.text.normalized == new.text.normalized && old.area.contains(new.area.center)
                && new.area.contains(old.area.center)
        }
        return !original.words.contains { $0.area.contains(point) } && !scene.words.contains { $0.area.contains(point) }
    }
    /// Allow the routine meaning of a trailing “press Return to confirm” to be
    /// attributed to that key only for clearly identified number keys. Any other
    /// sensitive verb, a missing label or an uncertain coordinate still requires review.
    static func goalForCheck(_ goal: String, item: PlanItem, scene: Snapshot, pending: [Instruction]) -> String {
        guard pending.count > 1, case .direct(let final) = pending.last,
            case .key(let key) = final.action, key.description == "return",
            case .click(let p, .single) = item.action, !item.needsPermission
        else { return goal }
        let labels = scene.controlLabels(near: p)
        guard labels.count == 1, let label = labels.first, !label.requiresReview,
            label.text.trimmed.count == 1, label.text.trimmed.allSatisfy({ $0.isASCII && $0.isNumber })
        else { return goal }
        let message = goal.normalized.trimmingCharacters(in: CharacterSet(charactersIn: "。！!."))
        guard message.hasSuffix("回车确认") else { return goal }
        return String(message.dropLast(2))
    }

    func revalidated(_ instruction: Instruction, _ item: PlanItem, on scene: Snapshot,
                     automaticEntry: Bool = false) throws -> PlanItem {
        guard scene.canContinueSequence(from: original, after: latest) else {
            throw SailError("连续操作的前台窗口、显示器或受保护状态已改变。")
        }
        var adjusted = item
        if case .locate(let name, _) = instruction {
            // No second click from old coordinates. The resolver used an entirely new OCR observation.
            guard WordLocator.targetName(name).normalized == item.target?.normalized else {
                throw SailError("连续操作中没有精确匹配的界面文字。")
            }
        } else if automaticEntry, case .hover = item.action,
                  scene.canKeepCue(from:original), scene.canKeepCue(from:latest) {
            // This check grants movement only. Following clicks and drags
            // are resolved separately against the frame after the reveal.
            return adjusted
        } else if let p = item.action.point {
            guard unchangedTarget(p, in:scene) else { throw SailError("原方案的下一个目标已经变化。") }
            if case .drag(_, let end) = item.action, scene.changed(near: end, from: original) {
                throw SailError("原方案中的拖放位置已变化。")
            }
        } else if item.action.changesDesktop {
            if count > 0, item.closesBrowserTab(in: original.focus.bundle),
               !scene.acceptsInput(item, since: original, automaticEntry: automaticEntry) {
                throw SailError("标签页已改变，未沿用原方案的关闭操作。")
            }
            guard latest.focus.field == scene.focus.field,
                  scene.acceptsInput(item, since: latest, automaticEntry: automaticEntry) else {
                throw SailError("连续输入前界面或焦点已变化。")
            }
            if case .text = item.action, scene.focus.textFocus == false {
                throw SailError("当前焦点不是输入框，未发送文字。请重新查看输入位置。")
            }
            if case .text = item.action, count > 0,
                scene.focus.field == nil || scene.focus.field != original.focus.field
            {
                adjusted.needsPermission = true
                adjusted.reason = "输入焦点在连续操作中有变化，请检查当前输入框"
            }
        }
        return adjusted
    }
}

extension ActionSequence {
    /// Reuse only labels in an exactly matching RGB patch, for a previously
    /// proposed coordinate. Text lookup and drag destinations always take a new reading.
    func borrowingLabels(near p: Spot, in fresh: Snapshot) -> Snapshot? {
        guard p.valid, count > 0, fresh.monitor == original.monitor,
            fresh.monitors == original.monitors, fresh.focus.sameWindow(as: original.focus),
            !fresh.focus.secure, let first = original.image, let current = fresh.image,
            first.width == current.width, first.height == current.height
        else { return nil }
        let window = Patch(around: p, width: 0.175, height: 0.114)
        let labels = original.controlLabels(near: p)
        guard !labels.isEmpty,
            labels.allSatisfy({ word in
                window.contains(Spot(word.area.x, word.area.y))
                    && window.contains(Spot(word.area.x + word.area.w, word.area.y + word.area.h))
            })
        else { return nil }
        guard let a = first.part(window), let b = current.part(window),
            a.width == b.width, a.height == b.height, let data = a.rgbaBytes(), data == b.rgbaBytes()
        else { return nil }
        return fresh.withLabels(labels)
    }
}

extension Snapshot {
    /// A coordinate-only proposal may have hit a different control after a
    /// list expanded. A missing reading, ambiguous text or a stale label is
    /// never evidence for releasing the previous click receipt.
    func controlName(at point: Spot, proposed: Snapshot?) -> String? {
        guard !focus.secure, !focus.isDesktop, alternateReading == nil else { return nil }
        let result: String
        if let proposed {
            guard ReceiptTarget(proposed).matchesView(self), let original = proposed.controlWord(at: point) else { return nil }
            result = original.text.normalized
            if words.isEmpty {
                guard unchangedPixels(from: proposed, in: original.area) else { return nil }
            } else {
                guard controlWord(at: point)?.text.normalized == result else { return nil }
            }
        } else {
            guard let name = controlWord(at: point) else { return nil }
            result = name.text.normalized
        }
        guard (2...32).contains(result.count), result.allSatisfy(\.isLetter),
              !Boundary.sensitive(result) else { return nil }
        return result
    }
}

extension CGImage {
    fileprivate func rgbaBytes() -> Data? {
        guard width > 0, height > 0, width <= 2048, height <= 2048 else { return nil }
        var result = Data(count: width * height * 4)
        let painted = result.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let ctx = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.interpolationQuality = .none
            ctx.setBlendMode(.copy)
            ctx.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return painted ? result : nil
    }
}

/// Pick the wait only when the next operation is known. A key can change
/// focus, a click can alter its own target, and a shortcut can open a sheet.
enum NextStepWait: Equatable {
    case full
    case focus
    case visible(Spot)

    static func select(after action: SailAction, next: Instruction, chain: ActionSequence) -> Self {
        if case .key(let key) = action, key.key == "return" || key.key.hasPrefix("f")
            || key.modifiers.contains(where: { $0 != .shift }) { return .full }
        guard case .direct(let item) = next else { return .full }
        if case .text = action {
            guard case .key(let key) = item.action, key.description == "tab" else { return .full }
        }
        switch item.action {
        case .click(let point, _), .hover(let point):
            if action.point != nil, !chain.revisits(point, including: action.point) {
                return .visible(point)
            }
            return .focus
        case .key, .text: return .focus
        default: return .full
        }
    }

    func ready(_ current: Snapshot, after before: Snapshot, in chain: ActionSequence) -> Bool {
        guard case .visible(let p) = self, current.canContinueSequence(from: chain.original, after: before),
              current.windowBounds == chain.original.windowBounds,
              current.image != nil, chain.original.image != nil else { return false }
        return !current.changed(near:p, from:chain.original)
    }
}

/// A validated same-window plan may advance when a small response is visible and
/// two consecutive observations agree. A click still requires the original target
/// and an additional pre-input observation. This never schedules an input itself.
struct LocalResponse {
    enum Target {
        case separate(Spot)
        case editor
        case afterText
    }
    private let target: Target
    private let origin: Snapshot
    private var observation: Snapshot?
    init?(last: SailAction, next: Instruction, chain: ActionSequence) {
        guard case .direct(let proposal) = next else { return nil }
        switch (last, proposal.action) {
        case (.click(let a, .single), .click(let b, .single)) where a.distance(to: b) > 0.07:
            target = .separate(b)
        // Typing can trigger validation or layout changes after the first
        // apparently stable frame. Do not skip the configured quiet period
        // before a click or Return that could submit the field.
        case (.click(_, .single), .text):
            target = .editor
        case (.text, .key(let key)) where key.description == "tab":
            target = .afterText
        default: return nil
        }
        origin = chain.original
    }

    private func targetReady(_ scene: Snapshot, after before: Snapshot) -> Bool {
        switch target {
        case .separate(let point):
            return !scene.changed(near: point, from: origin)
        case .editor:
            return scene.focus.field != nil && scene.focus.field != before.focus.field
        case .afterText:
            return scene.focus.field != nil && scene.focus.field == before.focus.field
        }
    }

    mutating func stable(_ scene: Snapshot, after before: Snapshot) -> Bool {
        // Focus can change several frames before the field is drawn. All
        // targets require visible feedback and two qualifying observations.
        guard scene.canContinueSequence(from: origin, after: before),
              let past = before.sample, let now = scene.sample,
              past.width == now.width, past.height == now.height,
              now.difference(from: past, threshold: 16) > 0.00012,
              targetReady(scene, after: before) else {
            observation = nil
            return false
        }
        defer { observation = scene }
        guard let previous = observation, previous.focus == scene.focus, let early = previous.sample else {
            return false
        }
        return now.difference(from: early, threshold: 20) < 0.00025
    }
}

/// A second look at a returning draft may borrow OCR only when the whole image
/// is an exact match, including all text and the input area. A single changed
/// pixel or a missing image requires a new reading.
extension Snapshot {
    func identicalImage(to other: Snapshot) -> Bool {
        guard monitor == other.monitor, monitors == other.monitors, focus == other.focus,
            let now = image, let prior = other.image, now.width == prior.width, now.height == prior.height
        else { return false }
        if now === prior { return true }
        guard let left = now.rgbaBytes(), let right = prior.rgbaBytes() else { return false }
        return left == right
    }
}

/// A second OCR pass can round a bounding box differently even on identical
/// pixels. Keep the original approved coordinate. Never move it to a new
/// reading, accept a crop-only comparison, or carry proof to another frame.
struct StationaryControl: @unchecked Sendable {
    private let image: CGImage
    private let word: WordBox
    private let point: Spot
    private let focus: Focus
    private let monitor: Monitor

    func matches(_ observed: WordBox, at position: Spot, in current: Snapshot) -> Bool {
        observed == word && point == position && current.image === image && current.focus == focus
            && current.monitor == monitor
    }

    static func review(_ item: PlanItem, proposed: Snapshot, fresh: Snapshot) -> Self? {
        guard case .click(let p, .single) = item.action, let label = item.target,
            let before = FinalLabel.exact(label, in: proposed),
            let now = FinalLabel.exact(label, in: fresh),
            before.text.utf16.elementsEqual(now.text.utf16),
            before.area.confirmsCenter(p), !now.area.confirmsCenter(p),
            now.area.valid, now.area.contains(p), before.area.contains(now.area.center),
            proposed.windowBounds == fresh.windowBounds,
            let pixels = fresh.image,
            abs(p.x - now.area.center.x) * Double(pixels.width) <= 2,
            abs(p.y - now.area.center.y) * Double(pixels.height) <= 2,
            proposed.words.filter({ $0.area.contains(p) }).count == 1,
            fresh.words.filter({ $0.area.contains(p) }).count == 1,
            fresh.identicalImage(to: proposed)
        else { return nil }
        return Self(image: pixels, word: now, point: p, focus: fresh.focus, monitor: fresh.monitor)
    }
}
