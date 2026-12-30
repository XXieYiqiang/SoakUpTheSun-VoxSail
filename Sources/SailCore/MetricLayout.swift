import Foundation

/// Interpret a grid only if its header identifies the requested column.
/// Otherwise use local labels, never a screen-wide maximum of digit runs.
struct MetricLayout {
    typealias Row = [WordBox]
    let field: MetricField
    private(set) var candidates = [MetricCandidate]()
    private(set) var uncertain = [Patch]()

    init(field: MetricField, words: [WordBox]) {
        self.field = field
        var rows = [Row]()
        let boxes = words.filter { $0.area.valid && $0.area.h < 0.25 && !$0.text.trimmed.isEmpty }
            .sorted { $0.area.center.y < $1.area.center.y }
        for box in boxes {
            if let first = rows.last?.first,
               box.area.center.y - first.area.center.y < min(first.area.h, box.area.h) * 0.56 {
                rows[rows.count - 1].append(box)
            } else {
                rows.append([box])
            }
        }
        for index in rows.indices {
            rows[index] = Self.joinUnits(rows[index].sorted { $0.area.x < $1.area.x })
        }
        for (index, row) in rows.enumerated() {
            let targets = row.indices.filter { field.header(row[$0].text.normalized) != nil }
            guard targets.count == 1, let column = targets.first, row.count >= 2,
                  row.contains(where: { Self.heading($0.text.normalized) && field.header($0.text.normalized) == nil }),
                  !row.contains(where: { $0.text.rangeOfCharacter(from: .decimalDigits) != nil }) else { continue }
            table(header: row, column: column, body: rows.dropFirst(index + 1))
            return
        }
        for index in rows.indices {
            cards(rows, index)
        }
    }

    /// A detached unit must not turn "12 万" into 12. Only join a unit
    /// immediately adjacent to a digit on the same baseline.
    private static func joinUnits(_ row: Row) -> Row {
        var result = Row()
        for word in row {
            if let previous = result.last, previous.text.trimmed.last?.isNumber == true,
               ["万", "億", "亿", "萬", "k", "m", "万次", "次", "元", "万元", "亿元", "秒", "分钟"]
                .contains(word.text.normalized),
               (-0.003...min(previous.area.h, word.area.h)).contains(word.area.x - previous.area.x - previous.area.w) {
                result[result.count - 1] = WordBox(previous.text + word.text, previous.area.metricUnion(word.area),
                                                    requiresReview: previous.requiresReview || word.requiresReview)
            } else {
                result.append(word)
            }
        }
        return result
    }

    private static func heading(_ key: String) -> Bool {
        ["名称", "标题", "商品", "商品名", "商品名称", "品名", "视频", "项目", "型号", "作者", "库存", "销量",
         "name", "item", "product", "title", "author"].contains(key)
            || MetricField.allCases.contains { $0.header(key) != nil }
    }

    private mutating func append(_ candidate: MetricCandidate) {
        if candidate.requiresReview { uncertain.append(candidate.valueArea) }
        if let previous = candidates.first(where: {
            $0.valueArea.contains(candidate.valueArea.center) && candidate.valueArea.contains($0.valueArea.center)
        }) {
            if previous.value != candidate.value || previous.title.normalized != candidate.title.normalized {
                uncertain.append(candidate.valueArea)
            }
            return
        }
        candidates.append(candidate)
    }

    private mutating func table(header: Row, column: Int, body: ArraySlice<Row>) {
        let label = header[column]
        let unit = field.header(label.text.normalized) ?? ""
        let nameColumn = header.firstIndex {
            ["名称", "标题", "商品", "商品名", "商品名称", "品名", "视频", "项目", "型号", "name", "item", "product", "title"]
                .contains($0.text.normalized)
        }
        let authorColumn = header.firstIndex { ["作者", "author"].contains($0.text.normalized) }
        let centers = header.map { $0.area.center.x }
        let anchor = centers[column]
        let spacing = centers.filter { $0 != anchor }.map { abs($0 - anchor) }.min() ?? 0
        guard spacing > 0, Set(centers).count == centers.count else { uncertain.append(label.area); return }
        let checkHeader = header.contains(where: \.requiresReview)
        var last = label.area
        for row in body {
            guard let first = row.first,
                  first.area.y - last.y - last.h <= max(0.11, 6 * max(last.h, first.area.h)) else { break }
            let columns = Dictionary(grouping: row) { word in
                centers.indices.min { abs(centers[$0] - word.area.center.x) < abs(centers[$1] - word.area.center.x) }!
            }
            let target = columns[column] ?? []
            let name: WordBox?
            if let nameColumn {
                name = columns[nameColumn]?.count == 1 ? columns[nameColumn]?.first : nil
            } else {
                name = row.first(where: { !target.contains($0) && Self.isTitle($0) })
            }
            let author = authorColumn.flatMap { columns[$0]?.first }
            guard let cell = target.first, target.count == 1, let name,
                  abs(cell.area.center.x - anchor) <= spacing * 0.42,
                  let value = MetricValue.read(cell.text, field: field, unit: unit)
            else {
                // An absent or offset cell can change any rank. Keep its expected
                // location for a targeted reread instead of borrowing a neighbour.
                if target.isEmpty && columns.count == 1 && name == nil { continue }
                uncertain.append(Patch(around: Spot(anchor, first.area.center.y), width: spacing * 0.9, height: first.area.h))
                continue
            }
            last = first.area
            append(MetricCandidate(reading: value, box: cell, name: name, author: author, uncertain: checkHeader))
        }
    }

    private static let marker = CharacterSet(charactersIn: " :：·|")
    private static let commentGlyphs = ["目", "日", "回", "田", "国", "曰"]

    private static func isTitle(_ box: WordBox) -> Bool {
        let key = box.text.normalized
        guard !key.isEmpty, !heading(key), !key.hasAny(["加载中", "加载失败", "loading", "综合排序", "最多播放"]),
              key.contains(where: \.isLetter),
              !key.hasPrefix("@"), !key.hasPrefix("作者"), !key.hasPrefix("up主"),
              !MetricField.allCases.flatMap(\.labels).contains(where: { key.hasPrefix($0) || key.hasSuffix($0) }),
              key.captures(#"[0-9]{4}年[0-9]+月[0-9]+日?"#) == nil,
              key.captures(#"[口囗d□▢目日回田国曰]?[0-9,.]+[万萬亿億km元]?(?:[目日回田国曰].*)?"#) == nil,
              key.captures(#".*[0-9]+:[0-9]{2}"#) == nil
        else { return false }
        return true
    }

    /// Labels at the left and suffixes are both common. Never split at a
    /// decimal point, or combine a second number with the first.
    private func labeled(_ text: String) -> MetricValue? {
        let raw = text.replacingOccurrences(of: "\u{FE0F}", with: "").trimmed
        let key = raw.lowercased()
        for label in field.labels {
            let body: String
            if key.hasPrefix(label) {
                body = String(raw.dropFirst(label.count))
            } else if key.hasSuffix(label) {
                body = String(raw.dropLast(label.count))
            } else { continue }
            let stripped = body.trimmingCharacters(in: Self.marker)
            if let value = MetricValue.read(stripped, field: field) { return value }
            if key.hasPrefix(label),
               let group = stripped.captures(#"([0-9,.，]+\s*[万萬亿億km]?)(?:次)?\s*[|·,，]?\s*(?:弹幕|点赞|播放|目|日|田|回|国|♥|▶|👍).+"#) {
                return MetricValue.read(group[1], field: field)
            }
        }
        return nil
    }

    /// Box-shaped video icons often become Han characters or Latin D in
    /// OCR. These are proposals for image review, never verified labels.
    private func proposed(_ text: String, next: String?) -> MetricValue? {
        let key = text.normalized
        if field == .plays {
            if let parts = key.captures(#"[口囗d□▢]([0-9,，.]+[万萬亿億km]?)(?:[目日回田国曰].*)?"#) {
                return MetricValue.read(parts[1], field: field)
            }
            if let next, Self.commentGlyphs.contains(where: next.hasPrefix) {
                return MetricValue.read(text, field: field)
            }
            if let parts = key.captures(#"([0-9,，.]+[万萬亿億km]?)[目日回田国曰].+"#) {
                return MetricValue.read(parts[1], field: field)
            }
        } else if field == .comments,
                  let parts = key.captures(#"(?:[口囗d□▢]?[0-9,，.]+[万萬亿億km]?)?[目日回田国曰]([0-9,，.]+[万萬亿億km]?)"#) {
            return MetricValue.read(parts[1], field: field)
        }
        return nil
    }

    private mutating func cards(_ rows: [Row], _ index: Int) {
        let row = rows[index]
        let start = candidates.count
        var consumed = Set<Int>()
        for i in row.indices where !consumed.contains(i) {
            var box = row[i]
            let key = box.text.normalized.replacingOccurrences(of: "\u{FE0F}", with: "")
            let next = i + 1 < row.count ? row[i+1] : nil
            let gap = next.map { $0.area.x - box.area.x - box.area.w } ?? 1
            let adjacent = gap >= -0.003 && gap <= max(0.018, box.area.h * 1.45)
            var unverified = false
            var value: MetricValue?
            if field == .date || field == .duration || (field == .price && key.hasAny(["元", "$", "¥", "￥"])) {
                value = MetricValue.read(box.text, field: field)
            }
            if value == nil { value = labeled(box.text) }
            if value == nil, let next, adjacent, field.labels.contains(key.trimmingCharacters(in: Self.marker)) {
                let prefix = ["¥", "￥", "$"].contains(key) ? key : ""
                value = MetricValue.read(prefix + next.text, field: field)
                if value != nil {
                    box = WordBox(next.text, box.area.metricUnion(next.area), requiresReview: box.requiresReview || next.requiresReview)
                    consumed.insert(i+1)
                }
            }
            if value == nil, let next, adjacent,
               field.labels.contains(next.text.normalized), let number = MetricValue.read(box.text, field: field) {
                value = number
                box = WordBox(box.text, box.area.metricUnion(next.area), requiresReview: box.requiresReview || next.requiresReview)
                consumed.insert(i+1)
            }
            if value == nil {
                value = proposed(box.text, next: adjacent ? next?.text.normalized : nil)
                unverified = true
            }
            guard let value else {
                if field.labels.contains(where: { key.hasPrefix($0) }),
                   key.contains(where: \.isNumber) || key.hasAny(["--", "加载", "未知", "…"]) || field.labels.contains(key) {
                    uncertain.append(box.area)
                } else if field == .date && (key.captures(#"[0-9]{4}[-./年].+"#) != nil
                                             || key.hasAny(["今天", "昨天", "分钟前", "小时前", "天前"])) {
                    uncertain.append(box.area)
                } else if field == .duration && key.captures(#"[0-9]+:[0-9:]+"#) != nil {
                    uncertain.append(box.area)
                }
                continue
            }
            let identity = Self.identity(near: box, rows: rows, index: index)
            append(MetricCandidate(reading: value, box: box, name: identity.name, author: identity.author, uncertain: unverified))
        }
        // If a repeated grid contains another aligned title with no readable
        // number, retain the missing cell as evidence against a confident rank.
        let cells = candidates.dropFirst(start)
        guard cells.count >= 2, let first = cells.first, rows.indices.contains(index + 1) else { return }
        let titles = rows[index + 1].filter { Self.isTitle($0) || $0.text.normalized.hasAny(["加载中", "loading"]) }
        guard let title = titles.first, title.area.y - first.valueArea.y <= 0.06 else { return }
        let missing = titles.filter { word in
            !cells.contains { abs($0.valueArea.x - word.area.x) <= max(0.02, word.area.w * 0.32) }
        }
        if titles.count - missing.count >= 2 {
            for word in missing {
                uncertain.append(Patch(word.area.x, first.valueArea.y, word.area.w, first.valueArea.h))
            }
        }
    }

    private static func identity(near box: WordBox, rows: [Row], index: Int) -> (name: WordBox?, author: WordBox?) {
        let bounds = box.area
        let line = rows[index]
        let left = line.last { $0.area.x + $0.area.w <= bounds.x + 0.002 }
        // A repeated time badge on the same baseline indicates a card
        // grid. A neighbouring card's caption cannot name this counter.
        let grid = line.filter { $0.text.normalized.captures(#"[0-9]{1,3}[:：][0-9]{2}(?:[:：][0-9]{2})?"#) != nil }.count >= 2
        if !grid, let left, isTitle(left), line.count == 2 || bounds.x - left.area.x - left.area.w <= 0.22 {
            return (left, nil)
        }
        // A card's metadata and first title line usually share the same
        // left edge. Use only a small local window and never a fixed grid.
        var choices = [(name: WordBox, score: Double)]()
        var authors = [WordBox]()
        for i in max(0, index - 3)...min(rows.count - 1, index + 4) where i != index {
            for word in rows[i] {
                let dx = abs(word.area.x - bounds.x)
                let dy = abs(word.area.center.y - bounds.center.y)
                guard dx <= max(0.024, bounds.w * 0.6), dy <= 0.09 else { continue }
                if ["作者", "@", "up主"].contains(where: word.text.normalized.hasPrefix) {
                    authors.append(word)
                } else if isTitle(word), dy <= max(0.055, word.area.h * 3) {
                    choices.append((word, dx + dy + (i < index ? 0.014 : 0)))
                }
            }
        }
        choices.sort { $0.score < $1.score }
        guard let first = choices.first else { return (nil,nil) }
        if choices.count > 1, choices[1].score - first.score < bounds.h * 0.3,
           first.name.text.normalized != choices[1].name.text.normalized { return (nil,nil) }
        return (first.name, authors.count == 1 ? authors.first : nil)
    }
}
