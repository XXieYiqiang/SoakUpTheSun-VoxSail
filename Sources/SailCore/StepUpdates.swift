import Foundation

/// This is a different channel from PlanProgress. Drawing a preview can
/// never manufacture a step. Network messages are still untrusted data.
public enum StepUpdate: Equatable, Sendable {
    /// Local signal for a typed act that may be followed by another act
    /// within the same native reply. Never accepted from decode(_:).
    case canExtend
    case aim(index: Int, point: Spot)
    case item(index: Int, sequence: Bool, data: Data)
    case more(index: Int)

    /// A private frame is scoped to one outstanding Q request by MacBridge.
    /// Recheck the types here before letting anything into that request.
    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= 100_000 else { throw ProposalError("动作消息过长。") }
        try PlanSyntax.check(data)
        let root = try Fields(JSONSerialization.jsonObject(with: data))
        try root.only("flow")
        let row = try Fields(root.raw["flow"] as Any)
        let index = try row.number("index")
        guard (0..<12).contains(index) else { throw ProposalError("动作序号超出本轮范围。") }
        if row.raw["aim"] != nil {
            try row.only("index aim")
            return .aim(index:index, point:try row.point("aim"))
        }
        if row.raw["more"] != nil {
            try row.only("index more")
            guard index > 0, try row.boolean("more") == true else { throw ProposalError("后续步骤的进度无效。") }
            return .more(index:index)
        }
        try row.only("index sequence step")
        guard let sequence = try row.boolean("sequence"), sequence || index == 0,
            let step = row.raw["step"] as? [String:Any] else { throw ProposalError("步骤消息缺少必要字段。") }
        return .item(index:index, sequence:sequence, data:try JSONSerialization.data(withJSONObject:step))
    }
}

public typealias StepReceiver = @MainActor @Sendable (StepUpdate) -> Void

/// A foreground visual request or its passive preparation may opt in.
/// Transcription, intent, probes and ordinary fetches never use this path.
public protocol StepTransport: ServiceTransport {
    func fetchSteps(_ request: URLRequest, api: ModelAPI,
                    update: @escaping @MainActor @Sendable (PlanProgress) -> Void,
                    receive: @escaping StepReceiver) async throws -> ModelReply
}

/// Foundation's object decoder collapses duplicate keys. Reject them,
/// including escaped spellings, before interpreting either a row or a plan.
/// The normal JSON decoder still validates numbers, escapes and structure.
enum PlanSyntax {
    static func check(_ data: Data) throws {
        let bytes = Array(data)
        var keys = [Set<String>]()
        var start: Int?
        var escape = false
        var plainASCII = true
        var previous: UInt8?
        for (i, b) in bytes.enumerated() {
            if let begin = start {
                if escape { escape = false; continue }
                if b == 92 { escape = true; plainASCII = false; continue }
                if b < 32 || b >= 128 { plainASCII = false }
                guard b == 34 else { continue }
                start = nil
                var j = i + 1
                while j < bytes.count, whitespace(bytes[j]) { j += 1 }
                if j < bytes.count, bytes[j] == 58 {
                    guard !keys.isEmpty, i - begin <= 512 else { throw ProposalError("方案的字段重复或名称无效。") }
                    // Most keys are plain protocol identifiers. Decode escapes,
                    // Unicode and control bytes with Foundation before checking
                    // uniqueness against *both* plain and escaped spellings.
                    let name: String?
                    if plainASCII { name = String(decoding: bytes[(begin + 1)..<i], as: UTF8.self) }
                    else { name = try? JSONDecoder().decode(String.self, from: Data(bytes[begin...i])) }
                    guard let name, keys[keys.count - 1].insert(name).inserted else {
                        throw ProposalError("方案的字段重复或名称无效。")
                    }
                }
            } else if b == 34 {
                start = i
                plainASCII = true
            } else if b == 123 || b == 91 {
                guard keys.count < 16 else { throw ProposalError("方案层次过深。") }
                keys.append([])
            } else if b == 125 || b == 93 {
                guard keys.popLast() != nil, previous != 44 else { throw ProposalError("方案分隔符无效。") }
            }
            if !whitespace(b) { previous = b }
        }
        guard start == nil, keys.isEmpty else { throw ProposalError("方案尚未闭合。") }
    }
    static func whitespace(_ b: UInt8) -> Bool { b == 32 || b == 9 || b == 10 || b == 13 }
}

/// Walk only newly appended UTF-8 from the final answer. Don't pull nested
/// objects, quoted examples, unclosed numbers or a later action out of an
/// invalid prefix. This scanner is used for HTTP SSE and Responses sockets.
struct StepReader: Sendable {
    var native = false
    var compactAct = false
    private var bytes: [UInt8] = []
    private var stack: [UInt8] = []
    private var quoted = false
    private var escaped = false
    private var start: Int?
    private var group: Bool?
    private var aimed = false
    private var separatorInItem: Int?
    private var announced = false
    private var allowsNote = false
    private var index = 0
    private var separator = 0
    private var pulse: ContinuousClock.Instant?
    private var stopped = false

    mutating func append(_ fragment: String, now: ContinuousClock.Instant = .now) -> [StepUpdate] {
        guard !stopped, !fragment.isEmpty else { return [] }
        guard bytes.count + fragment.utf8.count <= 100_000 else { stopped = true; return [] }
        var output: [StepUpdate] = []
        // Defer a terminal note only to the end of this fragment. If
        // the model has *already* contradicted it, no prefix is usable.
        var beforeNote: (data: Data, offset: Int)?
        do {
            for b in fragment.utf8 {
                bytes.append(b)
                if quoted {
                    if escaped { escaped = false }
                    else if b == 92 { escaped = true }
                    else if b == 34 { quoted = false }
                    continue
                }
                if b == 34 {
                    quoted = true
                } else if b == 44, stack == [125,93,125] {
                    // A note is terminal. A later parameter breaks that
                    // contract, so don't dispatch anything following it.
                    if beforeNote != nil || (announced && !allowsNote) { stopped = true; break }
                    separatorInItem = bytes.count - 1
                } else if b == 58, stack == [125,93,125], let start, group != nil, let split = separatorInItem,
                          bytes[(split + 1)..<(bytes.count - 1)].filter({ !PlanSyntax.whitespace($0) }) == Array("\"why\"".utf8) {
                    if allowsNote { allowsNote = false; continue }
                    var candidate = Data(bytes[start..<split])
                    candidate.append(125)
                    try PlanSyntax.check(candidate)
                    let fields = try Fields(JSONSerialization.jsonObject(with:candidate))
                    if Self.completeBeforeNote(fields) {
                        beforeNote = (candidate, bytes.count)
                    }
                } else if b == 91 || b == 123 {
                    guard stack.count < 14 else { stopped = true; break }
                    if b == 91, stack == [125] {
                        group = try header()
                        separator = bytes.count
                    } else if stack == [125,93] {
                        let delimiter = bytes[separator..<(bytes.count-1)].filter { !PlanSyntax.whitespace($0) }
                        guard group != nil, b == 123, index < 12, delimiter == (index == 0 ? [] : [44]) else {
                            stopped = true
                            break
                        }
                        start = bytes.count-1
                        aimed = false
                        announced = false
                        allowsNote = false
                        separatorInItem = nil
                    }
                    stack.append(b == 91 ? 93 : 125)
                } else if b == 93 || b == 125 {
                    guard stack.popLast() == b else { stopped = true; break }
                    if b == 93, stack == [125,93,125], let start, !aimed {
                        // An aim is passive even when a drag is still missing its end.
                        var cue = Data(bytes[start...])
                        cue.append(125)
                        try PlanSyntax.check(cue)
                        let row = try Fields(JSONSerialization.jsonObject(with:cue))
                        if let name = row.raw["op"] as? String,
                           PlannerCapabilities.byName[name]?.canAim == true,
                           let point = try? row.point("at") {
                            output.append(.aim(index:index,point:point))
                            aimed = true
                        }
                    } else if b == 125, stack == [125,93], let start, let group {
                        let item = Data(bytes[start...])
                        try PlanSyntax.check(item)
                        if announced || beforeNote != nil {
                            // An invalid trailing explanation also closes the
                            // path to later dependent actions.
                            let row = try Fields(JSONSerialization.jsonObject(with:item))
                            _ = try row.optional("why",max:180)
                            if let name = row.raw["op"] as? String, let required = PlanDecoder.fixedFields[name],
                               Set(row.raw.keys).subtracting(["why"]) != required {
                                stopped = true
                                break
                            }
                        }
                        if !announced {
                            if !aimed, let cue = Self.lateAim(item,index:index) { output.append(cue) }
                            output.append(.item(index:index,sequence:group,data:item))
                        }
                        beforeNote = nil
                        index += 1
                        separator = bytes.count
                        self.start = nil
                        if !group && !native || index == 12 { stopped = true; break }
                    } else if stack.isEmpty || b == 93 && stack == [125] {
                        stopped = true
                        break
                    }
                }
            }
            if !stopped, !announced, let beforeNote, let group {
                let suffix = bytes[beforeNote.offset...]
                if let first = suffix.first(where: { !PlanSyntax.whitespace($0) }), first != 34 {
                    stopped = true
                } else {
                    output.append(.item(index:index,sequence:group,data:beforeNote.data))
                    announced = true
                }
            }
            // An array or a string has its own unambiguous terminator.
            // Don't close numbers, infer missing fields, or cut a larger
            // fragment short if it already contains a following field.
            if !stopped, !announced, !quoted, stack == [125,93,125], let group, let start,
               let last = fragment.utf8.last(where: { !PlanSyntax.whitespace($0) }), last == 93 || last == 34 {
                var sample = Data(bytes[start...])
                sample.append(125)
                // A just-closed key is not a complete value. Keep reading.
                if let row = try? JSONSerialization.jsonObject(with:sample) as? [String:Any],
                   let name = row["op"] as? String, let required = PlanDecoder.fixedFields[name],
                   Set(row.keys) == required {
                    try PlanSyntax.check(sample)
                    if !aimed, let cue = Self.lateAim(sample,index:index) {
                        output.append(cue)
                        aimed = true
                    }
                    output.append(.item(index:index,sequence:group,data:sample))
                    announced = true
                    allowsNote = true
                }
            }
            if !stopped, !announced, index > 0, start != nil, pulse.map({ $0.duration(to:now) >= .milliseconds(100) }) ?? true {
                output.append(.more(index:index))
                pulse = now
            }
        } catch {
            stopped = true
        }
        if stopped { bytes = [] }
        return output
    }

    // Only a declared final note can be ignored. In particular a plain
    // coordinate with no kind can still become a right or modified click.
    // The foreground consumer applies the full typed decoder and policy.
    private static func completeBeforeNote(_ row: Fields) -> Bool {
        guard let op = row.raw["op"] as? String, let operation = PlannerCapabilities.byName[op] else { return false }
        return operation.readyBeforeReason(Set(row.raw.keys))
    }

    // Sorted schemas can put "at" before "op". Announce the cue as
    // soon as the verb is known, without dispatching an ambiguous tap.
    private static func lateAim(_ data:Data, index:Int) -> StepUpdate? {
        guard let row = try? Fields(JSONSerialization.jsonObject(with:data)),
              let op = row.raw["op"] as? String, PlannerCapabilities.byName[op]?.canAim == true,
              let point = try? row.point("at") else { return nil }
        return .aim(index:index,point:point)
    }

    private func header() throws -> Bool {
        guard bytes.count < 8192 else { throw ProposalError("方案头部过长。") }
        let data = Data(bytes + [93,125])
        try PlanSyntax.check(data)
        let root = try Fields(JSONSerialization.jsonObject(with:data))
        try root.onlyPlanHeader()
        let sequence = try root.boolean("sequence") ?? false
        let outcome = try root.optional("after")
        _ = try root.optional("title",max:70)
        _ = try root.optional("memo",max:600)
        if native && compactAct && root.raw.count != 1 { throw ProposalError("动作参数与工具不匹配。") }
        guard (root.raw["steps"] as? [Any])?.isEmpty == true,
              outcome == "observe" || sequence && outcome == nil ||
              (native && compactAct && root.raw.count == 1) else { throw ProposalError("等待完整方案。") }
        return sequence
    }
}
