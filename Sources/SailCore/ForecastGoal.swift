import Foundation

/// An association key only. Neither the planner prompt nor an opening ticket
/// ever receives this spelling. A dictated value owns all of its punctuation.
enum ForecastGoal {
    static let positionHint = "用户指的是当前画面中的位置。不要启动同名应用。先分辨列表正文和导航、广告，定位前核对对象。"

    static func key(_ words: String) -> String {
        guard words.utf8.count <= 1440, !LiveRevision.literal(words),
              !words.hasAny(["搜","查","找","输入","填写","写","复制","发给","发送","命名","改为","改成",
                             "文字","内容","文件","路径","网站","网页","网址","链接","标题","标签名","密码"]),
              !words.contains(where: { $0.isNewline }), words.rangeOfCharacter(from:.decimalDigits) == nil,
              words.rangeOfCharacter(from: CharacterSet(charactersIn: #"/\:：'"‘’“”「」『』《》<>[]【】()（）~@#%&=？?"#)) == nil
        else { return words }
        // Normalize only the introductory words and the separator before
        // the object. A space *inside* a name is never interchangeable.
        let line = words.trimmingCharacters(in: CharacterSet(charactersIn:" 　，,。!！"))
        let body = line.hasSuffix(".") && line.dropLast().last?.isASCII == false ? String(line.dropLast()) : line
        guard !body.contains("."),
              let prefix = body.range(of: #"^(?:(?:请|帮我|你|麻烦|给我|先|现在)[ 　]*){0,5}(?:点击|点开|双击|右击|打开|启动|切到|切换到|选择|点|滚动|向上|向下|往上|往下|看看|标注)[ 　]*"#,
                                      options:.regularExpression), prefix.upperBound < body.endIndex else { return words }
        return String(body[prefix].filter { !$0.isWhitespace }) + String(body[prefix.upperBound...])
    }

    static func same(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8) || key(lhs).utf8.elementsEqual(key(rhs).utf8)
    }
}

/// Scheduling only. Sharing a burst never grants permission to reuse a
/// result. Each consumer still checks the current turn, task and scene.
enum SpeechRevision {
    static func grows(_ next:String, after previous:String) -> Bool {
        guard !previous.isEmpty, next.utf8.starts(with:previous.utf8), next != previous,
              !LiveRevision.literal(next), !Boundary.sensitive(next),
              !LocalIntent.isAsideOrRefusal(next), !SpokenSubject.changesLocation(next,after:previous)
        else { return false }
        return PlanningFocus.growing(next,after:previous)
    }

    // A rolling quiet interval with an absolute deadline per burst.
    // New packets can replace pending work but cannot defer it forever.
    static func deadline(from start:ContinuousClock.Instant, now:ContinuousClock.Instant,
                         quiet:Duration, maximum:Duration) -> ContinuousClock.Instant {
        min(start + maximum, now + quiet)
    }
}

/// Retain values affecting tool choice, execution permission or budget.
/// Never hold a reference to the live controller in a forecast.
struct ForecastPolicy: Equatable {
    let speechTurn: Int?
    let mode: DriveMode
    let review: StepReview
    let live: Bool
    let route: PlanningRoute
    let local: Bool
    let planner: Bool
    let provider: BrowserSearch.Provider
    let display: UInt32?
    let restricted: Set<Chord>
    let cadence: Cadence
    let pictures: Bool
    let marks: Bool
    let steps: Int
    let requests: Int
    let site: WebsiteVisit?
    let browser: BrowserSearch.Browser?

    init(_ policy: NavigationPolicy) {
        speechTurn = policy.speechTurn
        mode = policy.mode
        review = policy.stepReview
        live = policy.continuousLive
        route = policy.planningRoute
        local = policy.localIntents
        planner = policy.preferPlanner
        provider = policy.searchProvider
        display = policy.displayID
        restricted = policy.boundary.reserved
        cadence = policy.cadence.normalized
        pictures = policy.keepPictures
        marks = policy.followMarks
        steps = policy.steps
        requests = policy.requests
        site = policy.typedSite
        browser = policy.focusBrowser
    }
}
