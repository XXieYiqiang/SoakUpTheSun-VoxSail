import Foundation

/// Keep the user's entire admitted wording on the trip. Only a finished
/// interval may become background. A pause, a plan or a click alone cannot
/// advance this cursor.
struct PreviousResult: Sendable {
    let prefix: String
    let through: Int
    let summary: String

    init?(_ trip: Trip) {
        guard !trip.forcedInspection, trip.searchFocus == nil,
              !trip.goal.isEmpty, !LiveRevision.literal(trip.goal),
              !ConversationHistory.privateContent(trip.goal), !Boundary.sensitive(trip.goal),
              !trip.steps.contains(where: { $0.delivery == .unverified || $0.delivery == .partialInput }),
              trip.execution?.states.contains(where: { [.uncertain,.manual,.queued].contains($0) }) != true
        else { return nil }
        let boundary = max(trip.previousResult?.through ?? 0, trip.requestBoundary)
        guard trip.steps.dropFirst(boundary).contains(where: {
            $0.delivery == .desktop || $0.delivery == .annotation || $0.delivery == .reply
        }) else { return nil }
        prefix = trip.goal + LiveRevision.additionSeparator
        through = trip.steps.count
        summary = ConversationHistory.clip(trip.result, 200)
    }

    func remainder(in trip: Trip) -> String? {
        guard trip.steps.count >= through, trip.goal.utf8.starts(with: prefix.utf8) else { return nil }
        let tail = String(trip.goal.dropFirst(prefix.count))
        return tail.trimmed.isEmpty ? nil : tail
    }
}

extension TravelStep.Delivery {
    var contextLabel: String {
        switch self {
        case .desktop: return "已发操作"
        case .annotation: return "已标注"
        case .observation: return "仅观察"
        case .reply: return "仅回复"
        case .partialInput: return "部分输入"
        case .unverified: return "待核对"
        }
    }
}

extension Trip {
    var openGoal: String { previousResult?.remainder(in:self) ?? goal }

    /// A fresh clause may refer to a visible result without saying "then".
    /// Identical names, elapsed time and matching verbs are not references.
    func dependsOnResult(_ words: String) -> Bool {
        let previous = RequestContinuity.latest(goal)
        let text = words.trimmed
        guard text.count <= 320, !text.isEmpty, !LiveRevision.literal(text),
              !LiveRevision.isCorrection(text), !ConversationHistory.privateContent(text),
              !SpokenContinuation.preamble(text),
              !SpokenContinuation.scopeOnly(text), !LocalIntent.isAsideOrRefusal(text),
              !ConversationCue.hasReplacement(text), ConversationCue.recognize(text) == nil,
              TaskChange.parse(text,spoken:true) == nil, TaskReference.parse(text) == nil,
              !RequestContinuity(previous:previous,request:text).independent,
              !PlanningFocus.urgency(text) else { return false }
        let key = SpokenContinuation.afterLead(text)
        guard !key.isEmpty, key != SpokenContinuation.afterLead(previous) else { return false }
        if selectionForSpeech && (SpokenContinuation.usesSelection(text) || SpokenContinuation.qualifiesSelection(text)) {
            return true
        }
        guard !ScreenReference.isIncomplete(text), !SpokenContinuation.needsObject(text) else { return false }
        return RequestContinuity.referencesResult(text)
    }
}

extension RequestContinuity {
    static func referencesResult(_ text: String) -> Bool {
        guard !text.isEmpty, text.count <= 320, !LiveRevision.literal(text) else { return false }
        if ScreenReference.position(in:text) != nil { return true }
        if ScreenReference.requestsAnnotation(text), SpokenContinuation.afterLead(text).captures(
            #"(?:圈|标|框|画)(?:出来|起来|出|上|一下)(?:吧|啊|呀)?"#) != nil { return true }
        let key = SpokenContinuation.afterLead(text)
        // Require a reference in argument position or a leading scope. A
        // reference inside a fresh search term must not bind the old task.
        return key.range(of: #"^(?:(?:把|将|给|在|从|对|按|根据|基于|用|就|再|也|继续|打开|点开|点击|选中|查看|分析|比较|圈出|标出|总结|解释|找出|选出|看看|一下)){0,5}(?:它们?|这几个|那几个|这两[个项条]|这其中|其中|这里面|从中|里面|刚才(?:的|那个|选|找|搜|圈|打开)|刚刚(?:的|那个|选|找|搜|圈|打开)|(?:这些|那些|这个|上面|当前|刚才的)?(?:结果|列表|页面|表格|候选项)(?:中|里|上)|(?:选|圈|找|搜)出来的)"#, options:.regularExpression) != nil
    }
}
