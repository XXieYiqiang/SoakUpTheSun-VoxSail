import Foundation

/// A read-only hit test. No implementation is allowed to invoke the
/// control here. Only the input lease holder can send the operation.
@MainActor package protocol NamedControlChecking: ScreenTextReading {
    func supportsPress(_ name: String, at point: Spot, in scene: Snapshot) async -> Bool
    func ownsLaunch(_ name:String, in scene:Snapshot) -> Bool
}

extension NamedControlChecking {
    package func ownsLaunch(_ name:String, in scene:Snapshot) -> Bool { false }
}

/// A small correction on the exact same OCR frame, before a preview is
/// verified. Screen content never supplies a new command or a second tap.
enum ClickAlignment {
    /// A pause can delimit the next command without a conjunction. Parse
    /// only a single, complete named press, never arbitrary trailing text.
    /// A reiterated launch with no object may separate the two clauses.
    /// This supplies a candidate, not evidence that anything was launched.
    static func buttonAfterPause(_ rest:String) -> String? {
        guard rest.utf8.count <= 300, !rest.contains(where:\.isNewline),
              let split = rest.captures(#"\s*(?:啊|呀|吧)?\s*[,，。；;]\s*(?:(?:哦|呃|嗯)[,， ]*)?(?:(?:打开|启动)(?:吧|呀|啊)?\s*[,，。；;]\s*)?([^,，。；;]+?)\s*[。！!]?"#) else { return nil }
        let next = split[1].trimmed
        guard !LiveRevision.hasFollowup(next), !LiveRevision.isCorrection(next),
              !LocalIntent.isAsideOrRefusal(next), !ConversationCue.hasReplacement(next),
              TaskChange.parse(next,spoken:true) == nil, TaskReference.parse(next) == nil,
              ConversationCue.recognize(next) == nil else { return nil }
        return exactControl(next)
    }

    /// The first clause can be retired only by a real launch receipt.
    /// A later task, suggestion, or model caption cannot supply that receipt.
    static func followingLaunch(_ trip:Trip) -> (button:String, app:String)? {
        guard trip.steps.count == 1, trip.steps.first?.delivery == .desktop,
              let launch = trip.liveOpening, !launch.prefix.isEmpty,
              !launch.name.isEmpty, trip.speechCoverage.launched == launch.name,
              trip.speechCoverage.acted == launch.prefix,
              trip.goal.hasPrefix(launch.prefix), trip.searchFocus == nil,
              !Boundary.sensitive(trip.goal), !LocalIntent.isAsideOrRefusal(trip.goal),
              !LiveRevision.literal(trip.goal), !ConversationCue.cutsLiveInput(trip.goal),
              !trip.goal.hasAny(["改为","不是","不要","如果","假设","或者","还是","例如","比如","？","?"])
        else { return nil }
        let rest = String(trip.goal.dropFirst(launch.prefix.count))
        let next: String
        if rest.hasPrefix(LiveRevision.additionSeparator) {
            next = String(rest.dropFirst(LiveRevision.additionSeparator.count))
        } else if let clause = LiveRevision.linkedClause(rest) {
            next = clause
        } else {
            guard let label = buttonAfterPause(rest) else { return nil }
            return (label,launch.name)
        }
        guard !next.contains(where:\.isNewline), !LiveRevision.hasFollowup(next),
              let label = exactControl(next) else { return nil }
        return (label,launch.name)
    }

    static func exactControl(_ text:String) -> String? {
        guard text.utf8.count <= 220, !text.contains(where:\.isNewline),
              !text.hasAny(["?","？","如果","比如","再","还是","不是","刚才","试试","能不能","不要","是不是",
                            "找出","下一个","换个","双击","右键","按住","拖动","点击了","点中了","重新"]),
              let name = spokenName(text), !ScreenReference.isPosition(name),
              !name.hasAny(["当前","屏幕","图标","那个","这个","右上","左上","底部","一下","其中","最近","可能","第"]),
              name.contains(where:\.isLetter), !Boundary.sensitive(name)
        else { return nil }
        // '选择' may ask the assistant to make a decision. Only a command
        // to press a named control is independent of the vision planner.
        let key = SpokenContinuation.afterLead(text)
        guard ["点开","点击","点按","单击","点一下","点"].contains(where:key.hasPrefix) else { return nil }
        return name
    }

    static func exactHit(_ name:String, in scene:Snapshot) -> PlanItem? {
        guard scene.focus.process > 0, scene.focus.window != 0, !scene.focus.isDesktop,
              let bounds = scene.windowBounds, scene.monitor.bounds.intersects(bounds),
              let match = try? WordLocator.locate(name,in:scene.words,partial:false),
              !match.requiresReview, match.area.valid, match.text.normalized == name.normalized,
              bounds.contains(match.area.rect(in:scene.monitor.bounds)),
              !scene.words.contains(where:{ $0 != match && $0.area.rect(in:scene.monitor.bounds)
                  .intersects(match.area.rect(in:scene.monitor.bounds)) })
        else { return nil }
        let named = PlanItem(.click(match.area.center,.single),target:match.text.trimmed)
        guard var anchored = aligned(named,goal:"",scene:scene) else { return nil }
        anchored.requiresNativePress = true
        return anchored
    }

    private static func spokenName(_ goal:String) -> String? {
        let latest = RequestContinuity.latest(goal)
        guard (2...96).contains(latest.count),
              !Boundary.sensitive(latest), SpeechAct(latest) == .request,
              !LiveRevision.literal(latest), !LiveRevision.hasFollowup(latest) else { return nil }
        let words = SpokenContinuation.afterLead(latest)
        guard let named = words.captures(#"(?:点开|点击|点按|单击|点一下|点|选择)(?:一下)?(?:按钮)?[「“]?([^，,；;！!。?？]{2,32}?)[」”]?(?:按钮)?(?:吧|呀|啊)?"#)?[1],
              !named.hasAny(["这个","那个","第一个","第二个","右边","左边","最上","最下","上面","下面","然后","再点","前一个","后一个"]),
              named.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        return named
    }

    static func aligned(_ item:PlanItem, goal:String, scene:Snapshot) -> PlanItem? {
        guard case .click(let point,.single) = item.action, point.valid, item.replyPin == nil,
              !item.needsPermission, !scene.words.isEmpty, scene.alternateReading == nil,
              !scene.focus.secure, !scene.focus.isDesktop, !Boundary.restricted(scene.focus.bundle),
              let name = item.target ?? spokenName(goal), !Boundary.sensitive(name),
              let hit = try? WordLocator.locate(name,in:scene.words,partial:false),
              hit.text.normalized == name.normalized, !hit.requiresReview, hit.area.valid else { return nil }
        let monitor = scene.monitor
        let rect = hit.area.rect(in:monitor.bounds)
        let raw = monitor.position(point)
        let center = monitor.position(hit.area.center)
        guard (6...66).contains(rect.height), (6...360).contains(rect.width),
              scene.windowBounds?.contains(center) != false,
              scene.windowBounds?.contains(raw) != false else { return nil }
        // Correct edge rounding and near misses. Never jump a row, slide
        // along a long line of text or borrow a hit from a neighbouring key.
        let tolerance = max(3.0,min(rect.height * 0.42,9))
        let dx = max(0,abs(raw.x-rect.midX)-rect.width/2)
        let dy = max(0,abs(raw.y-rect.midY)-rect.height/2)
        guard hypot(dx,dy) <= tolerance,
              hypot(raw.x-center.x,raw.y-center.y) <= max(20,min(60,rect.height*2.5)) else { return nil }
        let path = CGRect(x:min(center.x,raw.x),y:min(center.y,raw.y),
                          width:abs(center.x-raw.x),height:abs(center.y-raw.y)).insetBy(dx:-1.5,dy:-1.5)
        guard !scene.words.contains(where:{ candidate in
            candidate != hit && candidate.area.rect(in:monitor.bounds).intersects(path)
        }) else { return nil }
        var result = item
        result.action = .click(hit.area.center,.single)
        result.target = hit.text
        return result
    }
}
