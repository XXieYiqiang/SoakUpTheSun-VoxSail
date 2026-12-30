import Foundation

/// A comparison is about one named field. A bare number never establishes the field.
enum MetricField: String, CaseIterable, Sendable {
    case plays = "播放量", comments = "弹幕", likes = "点赞", duration = "时长", price = "价格", date = "日期"

    var labels: [String] {
        switch self {
        case .plays: return ["播放次数", "播放量", "观看次数", "观看量", "播放", "views", "plays", "▶", "▷", "►", "⏵"]
        case .comments: return ["弹幕数量", "弹幕数", "弹幕", "弹幕量", "danmaku"]
        case .likes: return ["点赞量", "点赞数", "点赞", "获赞", "赞", "likes", "👍", "♥", "❤"]
        case .duration: return ["视频时长", "播放时长", "时长", "片长", "duration"]
        case .price: return ["商品价格", "价格", "售价", "单价", "现价", "price", "￥", "¥", "$"]
        case .date: return ["发布日期", "发布时间", "更新日期", "更新时间", "日期", "date", "published"]
        }
    }

    /// Header unit belongs to the column, not to the adjoining OCR text.
    func header(_ key: String) -> String? {
        for label in labels where key.hasPrefix(label) {
            let rest = String(key.dropFirst(label.count))
            if rest.isEmpty { return "" }
            if let unit = rest.captures(#"[(（](万|萬|亿|億|k|m|元|万元|亿元|秒|分钟|次|万次)[)）]"#)?[1] {
                return unit
            }
        }
        return nil
    }
}

struct MetricOrder: Sendable {
    let field: MetricField
    let ascending: Bool
    let rank: Int
    var label: String {
        let high = rank == 1 ? "最" : "第\(rank)"
        let adjective: String
        switch field {
        case .date: adjective = ascending ? "早" : "新"
        case .duration: adjective = ascending ? "短" : "长"
        case .price: adjective = ascending ? "低" : "高"
        default: adjective = ascending ? "少" : "多"
        }
        return field.rawValue + high + adjective
    }

    init?(_ goal: String) {
        let key = goal.normalized.replacingOccurrences(of: "播放时长", with: "时长")
        // Leave filters, multiple requested fields and ranges to the planner.
        guard !key.hasAny(["前几", "前两", "前二", "前三", "倒数", "之外", "除去", "排除", "不算", "以下", "以上",
                           "超过", "至少", "不到", "之内", "以内", "之间", "分别", "不是", "不要选", "top"]),
              key.range(of: #"前[0-9一二三四五六七八九十]"#, options: .regularExpression) == nil else { return nil }
        var fields = MetricField.allCases.filter { key.hasAny($0.labels) }
        if key.hasAny(["最便宜", "最贵", "最低价", "最高价", "cheapest", "priciest"]) { fields.append(.price) }
        if key.hasAny(["最新", "最早", "latest", "newest", "oldest"]) { fields.append(.date) }
        if key.hasAny(["最长", "最短", "longest", "shortest"]) { fields.append(.duration) }
        if key.hasAny(["最多人看", "看的人最多", "观看最多", "观看最少"]) { fields.append(.plays) }
        guard let field = fields.first, Set(fields).count == 1 else { return nil }
        self.field = field
        let low = key.hasAny(["最低", "最小", "最少", "最短", "最早", "最便宜", "lowest", "fewest", "least", "shortest",
                              "oldest", "cheapest", "从低到高", "从少到多"])
        let high = key.hasAny(["最高", "最大", "最多", "最长", "最新", "最贵", "highest", "most", "longest",
                               "latest", "newest", "priciest", "从高到低", "从多到少"])
        guard !(low && high) else { return nil }
        if key.contains("第") {
            guard let parts = key.captures(#"[^第]*第([1-9][0-9]?|[一二三四五六七八九十])(?![0-9一二三四五六七八九十])(高|低|少|多|长|短|贵|便宜|早|新|名)?[^第]*"#),
                  let n = Int(parts[1]) ?? ["一":1,"二":2,"三":3,"四":4,"五":5,"六":6,"七":7,"八":8,"九":9,"十":10][parts[1]],
                  !key.hasAny(["第\(parts[1])行", "第\(parts[1])列", "第\(parts[1])页", "第\(parts[1])个"])
            else { return nil }
            rank = n
            ascending = low || ["低", "少", "短", "便宜", "早"].contains(parts[2])
        } else {
            guard low || high else { return nil }
            rank = 1
            ascending = low
        }
    }
}

struct MetricValue {
    let display: String
    let value: Double
    /// Half the displayed increment for abbreviated values, zero for exact counts.
    var rounding = 0.0
    var currency: String?

    static func read(_ raw: String, field: MetricField, unit: String = "") -> MetricValue? {
        let text = raw.trimmed
        let key = text.folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "，", with: ",").replacingOccurrences(of: "：", with: ":")
        guard !text.isEmpty, text.count <= 64 else { return nil }
        if field == .date {
            guard let groups = key.captures(#"([0-9]{4})([-./年])([0-9]{1,2})([-./月])([0-9]{1,2})(日?)"#),
                  (groups[2] == "年" ? groups[4] == "月" : groups[2] == groups[4] && groups[6].isEmpty),
                  let year = Int(groups[1]), year > 0, let month = Int(groups[3]), (1...12).contains(month),
                  let day = Int(groups[5]) else { return nil }
            let leap = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
            let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
            guard (1...days[month-1]).contains(day) else { return nil }
            return MetricValue(display: text, value: Double(year * 10000 + month * 100 + day))
        }
        if field == .duration {
            if let groups = key.captures(#"(?:([0-9]{1,4}):)?([0-9]{1,4}):([0-5][0-9])"#),
               let minutes = Int(groups[2]), let seconds = Int(groups[3]), groups[1].isEmpty || minutes < 60 {
                let total = (Int(groups[1]) ?? 0) * 3600 + minutes * 60 + seconds
                return MetricValue(display: text, value: Double(total))
            }
            let effective = key.hasSuffix(unit) ? "" : unit
            guard let groups = (key + effective).captures(#"(?:([0-9]{1,4})小时)?(?:([0-9]{1,4})分(?:钟)?)?(?:([0-9]{1,5})秒)?"#)
            else { return nil }
            return MetricValue(display: text + effective, value: (Double(groups[1]) ?? 0) * 3600
                               + (Double(groups[2]) ?? 0) * 60 + (Double(groups[3]) ?? 0))
        }
        guard let pieces = key.captures(#"([¥￥$]?)\s*((?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)(?:\.[0-9]+)?)\s*([万萬亿億km]?)\s*(元|次|人次)?"#)
        else { return nil }
        let amount = pieces[2].replacingOccurrences(of: ",", with: "")
        guard let n = Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX")), amount.count <= 16 else { return nil }
        let price = field == .price
        guard price ? ["", "元"].contains(pieces[4]) : pieces[1].isEmpty && pieces[4] != "元",
              pieces[1] != "$" || (pieces[4] != "元" && !unit.contains("元")),
              !unit.hasAny(["秒", "分钟"]), price || !unit.contains("元") else { return nil }
        let scales: [String: Double] = ["万": 1e4, "萬": 1e4, "亿": 1e8, "億": 1e8, "k": 1e3, "m": 1e6]
        let inherited = unit.first.flatMap { scales[String($0)] }
        let suffix = scales[pieces[3]]
        guard inherited == nil || suffix == nil || suffix == inherited,
              inherited == nil || suffix != nil || pieces[4].isEmpty else { return nil }
        let multiplier = suffix ?? inherited ?? 1
        let result = NSDecimalNumber(decimal: n * Decimal(multiplier)).doubleValue
        guard result <= 9e15, price || result.rounded() == result else { return nil }
        let decimals = amount.split(separator: ".").dropFirst().first?.count ?? 0
        let precision = multiplier / pow(10.0, Double(decimals))
        let currency = pieces[1] == "$" ? "USD" : (!pieces[1].isEmpty || pieces[4] == "元" || unit.contains("元") ? "CNY" : nil)
        let display = text + (pieces[3].isEmpty && pieces[4].isEmpty ? unit : "")
        return MetricValue(display: display, value: result, rounding: precision > 1 ? precision * 0.5 : 0, currency: currency)
    }
}
