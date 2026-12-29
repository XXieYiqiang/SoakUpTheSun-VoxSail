import Foundation

/// Preserve verbatim typing. A second interpretation is offered only
/// outside an editor in named mode, with two unique, visible controls.
struct EntryChoice: Sendable {
    let value: String
    let entry: WordBox
    let destination: WordBox

    static func parts(literal: String, goal: String) -> (value: String, destination: String)? {
        guard goal.utf8.count <= 600,
            !Boundary.sensitive(goal),
            !goal.contains(where: { QuoteScanner.pairs[$0] != nil || QuoteScanner.pairs.values.contains($0) }),
            let pieces = literal.captures(
                #"([^\n\r\t，,。；;]{1,64})[，,]\s*(?:然后|接着|再)(?:点击|点按|单击|选择)?([^\n\r\t，,。；;]{2,20})[。!]?"#),
            let last = FinalLabel.requested(goal), pieces[2].trimmed == last, !pieces[1].trimmed.isEmpty
        else { return nil }
        return (pieces[1].trimmed, last)
    }

    init?(literal: String, trip: Trip, scene: Snapshot) {
        guard scene.focus.textFocus == false, !scene.focus.secure, !Boundary.restricted(scene.focus.bundle),
            trip.steps.isEmpty, trip.mode != .coach,
            let (text, last) = Self.parts(literal: literal, goal: trip.goal),
            let target = FinalLabel.exact(last, in: scene), last.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " })
        else { return nil }
        let form = ControlPlan(PlanningContext(trip: trip, scene: scene))
        guard form.fieldEntries.count == 1, let opening = form.fieldEntries.first,
            ["编辑", "开始编辑", "新增", "新建", "创建", "录入", "填写", "编写", "输入", "撰写", "new", "edit", "compose"].contains(
                where: opening.normalized.hasPrefix),
            !Boundary.sensitive(opening), let first = FinalLabel.exact(opening, in: scene),
            first.text != last, !first.area.contains(target.area.center), !target.area.contains(first.area.center),
            form.offer.contains(last)
        else { return nil }
        value = text
        entry = first
        destination = target
    }

    var question: String {
        "没有输入焦点。要先点「\(entry.text)」，输入「\(value)」，然后点「\(destination.text)」吗？"
    }
    var steps: [Instruction] {
        func tap(_ box: WordBox) -> Instruction {
            .direct(
                PlanItem(
                    .click(box.area.center, .single), reason: "点按「\(box.text)」", needsPermission: true, target: box.text
                ))
        }
        return [tap(entry), .direct(PlanItem(.text(value), needsPermission: true)), tap(destination)]
    }
}

extension ModelSettings {
    /// Preparing the local transport does not start inference. Keep ordinary
    /// local commands out of remote planners and credential lookup.
    public func requiresPlanner(for request: String, preferPlanner: Bool) throws -> Bool {
        try requiresPlanner(for: request, policy: NavigationPolicy(preferPlanner: preferPlanner), applications: nil)
    }

    /// Only Studio's complete, discrete requests opt into deterministic
    /// shortcuts. Navigation still resolves the command and enforces its policy.
    package func requiresPlanner(for request: String, policy: NavigationPolicy, applications: Set<String>?) throws -> Bool {
        guard enabled else { return false }
        let cue = ConversationCue.recognize(request)
        guard cue != .recall && cue != .dismiss else { return false }
        guard let plan = try Commands.parse(request) else { return true }
        if policy.preferPlanner {
            guard let applications, policy.localIntents, !policy.continuousLive, !policy.visualIntent,
                  policy.mode != .coach, !controlledTransport, notes.trimmed.isEmpty,
                  plan.count == 1, case .direct(let step) = plan[0], !step.needsPermission,
                  !request.contains(where: \.isNewline) else { return true }
            // Recheck the original wording. Parsing may have removed a
            // question mark, correction or incomplete spoken continuation.
            switch step.action {
            case .launch(let app):
                guard let opening = LiveOpening.match(request, names: applications),
                      opening.name.normalized == app.normalized,
                      LiveOpening.remainder(in: request, after: opening.prefix) == "" else { return true }
                return false
            case .scroll(let amount, nil) where (1...60).contains(amount.magnitude):
                let explicit = #"(?:请你帮我|请帮我|请你|请|帮我|麻烦你)?\s*(?:向|往)(?:上|下)(?:滚动|滑动)"#
                return request.captures(explicit + #"\s*(?:\d{1,2}|两|[一二三四五六七八九十]{1,3})\s*行[。！!]?"#) == nil
            default: return true
            }
        }
        guard onDevice, tuning.controls, plan.count == 1, case .direct(let row) = plan[0],
            case .text(let literal) = row.action
        else { return false }
        return EntryChoice.parts(literal: literal, goal: request) != nil
    }
}
