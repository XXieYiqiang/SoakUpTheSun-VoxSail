import Foundation

/// A snapshot of the request the service actually received on one branch.
/// A fork can omit only an identical prefix. Corrections, rotating history
/// windows and edited notes always carry their full replacement.
struct PlannerDelta {
    private typealias Map = [String:Any]
    /// A continuation adopts a whole prefix or none of it. Store one
    /// canonical array per field instead of a Data object per action.
    private struct Prefix {
        let count: Int
        let bytes: Data

        init?(_ rows: [Any]) {
            guard !rows.isEmpty,
                  let data = try? JSONSerialization.data(withJSONObject: rows, options: .sortedKeys) else { return nil }
            count = rows.count
            bytes = data
        }

        func matches(_ rows: [Any]) -> Bool {
            guard rows.count >= count else { return false }
            let head = rows.count == count ? rows : Array(rows.prefix(count))
            return (try? JSONSerialization.data(withJSONObject: head, options: .sortedKeys)) == bytes
        }
    }
    private var lists = [String: Prefix]()
    private var goal = ""
    static let instructions = """

    续接同一任务。continued 给出各数组已提供的前缀条数，本轮从其后接读。taskAges 按原顺序更新已省略历史任务的距今秒数。其余数组以本轮为准。缺少 goal 时沿用原目标，goalAdded 为新增原话。按最新画面定位，按回执判断进度。
    """
    init(_ packet:[String:Any] = [:]) {
        goal = packet["goal"] as? String ?? ""
        for (key,array) in Self.arrays(packet) { lists[key] = Prefix(array) }
        if let history = packet["conversation"] as? Map, let dialogue = history["dialogue"] as? [Any] {
            lists["dialogue"] = Prefix(dialogue)
            if let tasks = history["tasks"] as? [Map] {
                lists["tasks"] = Prefix(Self.facts(tasks))
            }
        }
    }

    // Age is the only volatile field. A reordering, new outcome, revised
    // wording, or expired receipt forces a replacement of the task list.
    private static func facts(_ tasks:[Map]) -> [Map] {
        tasks.map { $0.filter { $0.key != "ageSeconds" } }
    }
    private static func arrays(_ message:Map) -> [(String,[Any])] {
        ["actions","notes"].compactMap { name in (message[name] as? [Any]).map { (name,$0) } }
    }
    func trim(_ input:inout [[String:Any]]) throws -> Int {
        guard let row = input.lastIndex(where: { $0["role"] as? String == "user" }),
              var parts = input[row]["content"] as? [Map],
              let index = parts.firstIndex(where: { $0["type"] as? String == "input_text" }),
              let text = parts[index]["text"] as? String,
              var message = try? JSONSerialization.jsonObject(with:Data(text.utf8)) as? Map,
              let latest = message["goal"] as? String, !goal.isEmpty,
              latest.hasPrefix(goal), latest.utf8.starts(with: goal.utf8) else { return 0 }
        var kept = [String:Int]()
        func omit(_ name:String, _ values:[Any]) -> [Any] {
            guard let before = lists[name], before.matches(values) else { return values }
            kept[name] = before.count
            return Array(values.dropFirst(before.count))
        }
        for (key,array) in Self.arrays(message) { message[key] = omit(key,array) }
        if var conversation = message["conversation"] as? Map, let dialogue = conversation["dialogue"] as? [Any] {
            conversation["dialogue"] = omit("dialogue",dialogue)
            if let tasks = conversation["tasks"] as? [Map], let prior = lists["tasks"],
               prior.count == tasks.count, prior.matches(Self.facts(tasks)) {
                let ages = tasks.compactMap { $0["ageSeconds"] as? Int }
                if ages.count == tasks.count {
                    kept["tasks"] = prior.count
                    conversation["tasks"] = [Map]()
                    conversation["taskAges"] = ages
                }
            }
            message["conversation"] = conversation
        }
        message["goal"] = nil
        if latest != goal { message["goalAdded"] = String(latest.dropFirst(goal.count)) }
        message["continued"] = kept
        let data = try JSONSerialization.data(withJSONObject:message,options:[.sortedKeys,.withoutEscapingSlashes])
        parts[index]["text"] = String(decoding:data,as:UTF8.self)
        input[row]["content"] = parts
        return text.utf8.count - data.count - Self.instructions.utf8.count
    }
}
