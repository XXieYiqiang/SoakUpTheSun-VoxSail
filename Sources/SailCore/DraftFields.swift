import Foundation

// This attestation is valid only on the current snapshot, for an entire
// editor we just populated. No editor value travels back to the caller.
package enum EntryEvidence: String {
    case exact, unavailable, different, selection, completion, changed
}

@MainActor package protocol OwnEntryChecking: WorkSurface {
    func checkOwnEntry(_ expected: String, in focus: Focus) -> EntryEvidence
}

/// Retain only the AX witness for one acknowledged write across a worker
/// handoff. The new owner still needs fresh speech, a new snapshot, exact
/// readback and its own driver claim. Never retain held keys or images.
@MainActor package protocol EditorWitnessSurface: OwnEntryChecking {
    func releaseInputs(keepingWrite version:UUID)
}

/// Text written by this task to other controls of the same window. A final
/// submit may include all of them even though only one has keyboard focus.
/// No accessibility value or screen image is retained.
struct DraftFields: Sendable {
    private struct Entry: Sendable {
        let area: EditorArea
        let value: String
        let wholeField: Bool
    }
    private var owner: Focus?
    private var fields = [String: Entry]()
    private var unknown = false

    mutating func record(_ value: String, at focus: Focus, startedEmpty: Bool = false) {
        if let owner, !owner.sameWindow(as: focus) { self = Self() }
        owner = focus
        guard let id = focus.field, !id.isEmpty, !focus.secure, !Boundary.restricted(focus.bundle),
            fields[id] != nil || fields.count < 12
        else {
            unknown = true
            return
        }
        fields[id] = Entry(area: focus.editorArea, value: value, wholeField: startedEmpty)
    }

    func completeValue(in focus: Focus) -> String? {
        guard !unknown, let owner, owner.sameWindow(as: focus), owner.field == focus.field, let id = focus.field,
            let last = fields[id], last.wholeField
        else { return nil }
        return last.value
    }

    func onlyCompleteEntry(in focus: Focus) -> String? {
        guard fields.count == 1, focus.textFocus == true, !focus.secure,
              !Boundary.restricted(focus.bundle) else { return nil }
        return completeValue(in:focus)
    }

    /// A fresh, exact reading of the one complete field just filled can
    /// outlive a blinking caret or a suggestion list. Never use a partial
    /// edit or a different control as evidence for submitting a form.
    func confirmsReturn(_ item: PlanItem, after input: SailAction?, from proposed: Snapshot,
                        in current: Snapshot) -> Bool {
        guard case .key(let key) = item.action, key.description == "return",
              case .text(let value) = input, current.sameEditor(as: proposed),
              owner == current.focus, onlyCompleteEntry(in: current.focus) == value,
              current.alternateReading == nil,
              current.focus.editorArea.containsDraft(value, on: current.monitor, words: current.words)
        else { return false }
        return true
    }

    /// Re-read complete entries before submitting, even without a task switch.
    /// A short insertion in a nonempty editor is not the entire document.
    /// Multiple fields must be checked together, including those without focus.
    func beforeSubmission(_ item: PlanItem, in scene: Snapshot, goal: String) -> Bool {
        guard fields.count > 1 || fields.values.contains(where: { $0.wholeField }), let owner,
            owner.sameWindow(as: scene.focus)
        else { return false }
        switch item.action {
        case .key(let key): return key.key == "return" || key.description == "command+s"
        case .click:
            guard let desired = FinalLabel.requested(goal)?.normalized else { return false }
            return item.target?.normalized == desired || SubmissionReceipt(item, in: scene) == .button(desired)
        default: return false
        }
    }
    func readingFailure(in scene: Snapshot) -> String? {
        guard let owner, owner.sameWindow(as:scene.focus) else { return "window" }
        guard !scene.focus.secure, scene.focus.textFocus == true else { return "focus" }
        guard let id = owner.field, id == scene.focus.field, let active = fields[id] else { return "identity" }
        guard scene.focus.editorArea != .unavailable else { return "geometry" }
        guard scene.focus.editorArea.containsDraft(active.value, on:scene.monitor, words:scene.words) else {
            return scene.words.isEmpty ? "emptyOCR" : "fieldOCR"
        }
        return matchesOthers(on:scene, origin:owner) ? nil : "otherFields"
    }

    func verifyAll(in scene: Snapshot) throws {
        if readingFailure(in:scene) != nil {
            throw SailError("表单中有已写入的栏位无法核对，未继续提交。")
        }
    }

    func matchesOthers(on snapshot: Snapshot, origin: Focus) -> Bool {
        guard let owner, owner.sameWindow(as: origin) else { return true }
        guard !unknown else { return false }
        let saved = fields.filter { $0.key != origin.field }
        guard !saved.isEmpty else { return true }
        let here = snapshot.focus
        guard origin.sameWindow(as: here), origin.field == here.field,
            case .bounds(let old) = origin.editorArea, case .bounds(let current) = here.editorArea,
            abs(old.width - current.width) < 1, abs(old.height - current.height) < 1
        else { return false }
        var checked = [current]
        for item in saved.values {
            guard case .bounds(let prior) = item.area else { return false }
            let box = prior.offsetBy(dx: current.minX - old.minX, dy: current.minY - old.minY)
            guard !checked.contains(where: { $0.intersects(box) }),
                EditorArea.bounds(box).containsDraft(item.value, on: snapshot.monitor, words: snapshot.words)
            else { return false }
            checked.append(box)
        }
        return true
    }
}


/// A speech addition is not a rollback. A repeated value is only the same
/// entry when it still belongs to the same target. This state is local to
/// one uninterrupted task and contains no editor contents read from macOS.
struct LiveEntryReceipts: Sendable {
    private enum Target: Equatable, Sendable {
        case address, point(Spot)
    }
    private struct Write: Sendable {
        let screen: UInt32
        let focus: Focus
        let target: Target?
    }
    private var source: Target?
    private var submitted = false
    // A prior Return is a receipt for a submission, not for the key forever.
    // Track only an uninterrupted command-L → new text → Return sequence.
    private var addressFocus: (screen:UInt32, focus:Focus)?
    private var freshAddress: Write?

    func hasNewAddress(in scene: Snapshot) -> Bool {
        guard let entry = freshAddress, entry.screen == scene.monitor.id,
              entry.focus.sameWindow(as:scene.focus), scene.focus.window != 0,
              !scene.focus.isDesktop, !scene.focus.secure, scene.focus.textFocus != false,
              entry.focus.field == scene.focus.field else { return false }
        return true
    }
    private var writes = [String:Write]()
    private var sealed = Set<String>()

    mutating func delivered(_ action:SailAction, in scene:Snapshot) {
        let selected = addressFocus
        addressFocus = nil
        freshAddress = nil
        switch action {
        case .key(let chord) where chord.focusesBrowserAddress && BrowserNavigation.supports(scene.focus.bundle):
            addressFocus = (scene.monitor.id,scene.focus)
            source = .address
        case .click(let point,.single):
            source = .point(point)
        case .text(let value):
            let entry = Write(screen:scene.monitor.id,focus:scene.focus,target:source)
            if let selected, selected.screen == scene.monitor.id,
               selected.focus.sameWindow(as:scene.focus), !scene.focus.secure,
               !value.trimmed.isEmpty, !value.contains(where:{ $0.isNewline || $0 == "\t" }) {
                let key = value.normalized
                if !writes.keys.contains(where:{ $0.normalized == key }) { freshAddress = entry }
            }
            writes[value] = entry
            submitted = false
        case .key(let chord) where chord.key == "return":
            submitted = true
            source = nil
        case .launch, .drag, .key: source = nil
        default:break
        }
    }
    mutating func markAddition() {
        sealed.formUnion(writes.keys)
    }
    /// Keep evidence of delivered text across a task switch. Focus and
    /// Return eligibility can only be established in the current turn.
    func parked() -> Self {
        var copy = Self()
        copy.writes = writes
        copy.sealed = Set(writes.keys)
        return copy
    }
    func repeats(_ value:String, at scene:Snapshot) -> Bool {
        guard sealed.contains(value), let old = writes[value] else { return false }
        let here = scene.focus
        guard old.screen == scene.monitor.id, !here.secure, !here.isDesktop else { return true }
        if !old.focus.sameWindow(as:here) {
            return here.window == 0 || old.focus.window == 0
        }
        if let before = old.focus.field, let after = here.field, !before.isEmpty, !after.isEmpty {
            return before == after
        }
        // A committed address-bar search followed by a page-field click is
        // an independent entry even on browsers with no AX field identifier.
        guard submitted else { return true }
        switch (old.target,source) {
        case (.address?,.point?), (.point?,.address?):return false
        default:return true
        }
    }
}
