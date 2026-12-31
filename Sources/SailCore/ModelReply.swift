import Foundation

public struct ModelReply: Equatable, Sendable {
    struct Call: Equatable, Sendable {
        let id: String, name: String, arguments: String
    }
    var calls = [Call]()
    // Number of adopted steps per call. Notes consume no action slots.
    // Zero on any other tool means a skipped dependency.
    var callWidths = [Int]()
    var callIssues = [String:String]()
    // Use only fixed labels here. Arguments, tool IDs and unknown names
    // may contain screen or user data and must not enter diagnostics.
    var visualToolSummary: String? {
        let labels = calls.enumerated().compactMap { index, call -> String? in
            guard let label = PlannerCapabilities.functionByName[call.name]?.label else { return nil }
            if callIssues[call.id] != nil { return label + "（参数或顺序无效）" }
            if callWidths.indices.contains(index), callWidths[index] == 0 { return label + "（跳过）" }
            return label
        }
        return labels.isEmpty ? nil : "规划返回 " + labels.joined(separator:"、")
    }
    var call: Call? {
        get { calls.count == 1 ? calls.first : nil }
        set { calls = newValue.map { [$0] } ?? []; callWidths = []; callIssues = [:] }
    }
    public var content: String
    public var usage: ModelUsage?
    public init(_ content: String, usage: ModelUsage? = nil) {
        self.content = content
        self.usage = usage
    }
}

public struct ReplyAccumulator: Sendable {
    private let api: ModelAPI
    public private(set) var text = ""
    private var done = false
    private var stop = false
    private var responseID: String?
    private var messageID: String?
    private var outputIndex: Int?
    private var bill: ModelUsage?
    private var lastIndex: Int?
    // Indexed Responses events can be replayed by a reconnecting peer. Keep
    // exact bytes for this request only, within the existing event/byte caps.
    // Content alone is not an identity: intentional repeated keystrokes and
    // equal deltas with distinct sequence numbers must both be preserved.
    private var seen = [Int: String]()
    private var finalEvent: String?
    private var events = 0
    private var bytes = 0
    private static let incomplete = SailError("模型回复不完整，未执行任何新动作。")
    private static let malformed = SailError("无法理解模型服务的回包，请检查接口类型和流式设置。")
    private static let refused = SailError("模型没有给出可用方案，请检查问题和模型的能力。")
    private typealias Map = [String: Any]
    private var tools = Set<String>()
    private var actFormat = PlannerTools.ActFormat.original
    private struct Pending: Sendable {
        let id:String
        let callID:String
        let name:String
        var index:Int?
        var arguments = ""
        var unread = ""
        var sealed = false
    }
    private var pending = [Pending]()
    private var reasoning = Set<Int>()
    private var nextOutput = 0
    private var early = [Instruction]()
    private var stepCount:Int { early.count }
    private var stopped = false
    private var callMode: PlannerTools.CallMode = .single
    private var restrictedScope: PlannerTools.Scope?
    private var nativeFeed:Bool { callMode == .visual }
    private var accepted = [ModelReply.Call]()
    private var widths = [Int]()
    private var callIssues = [String:String]()
    private var streamedAct = false
    private var argumentBytes = 0
    /// A tool argument can arrive well before its first complete, displayable step.
    /// Headers, role announcements and an empty tool declaration are not output.
    var hasGeneratedContent: Bool { !text.isEmpty || argumentBytes > 0 }
    private var firstContent:Int? {
        pending.indices.filter { !PlannerTools.isAside(pending[$0].name) }.min {
            (pending[$0].index ?? $0) < (pending[$1].index ?? $1)
        }
    }
    // A separate, display-only projection of the visible calls. Never
    // concatenate their payloads with the action reader's byte stream.
    var drawingPrefixes:[String] {
        guard !done, argumentBytes <= 48000 else { return [] }
        var result = [String]()
        for i in pending.indices.sorted(by:{ (pending[$0].index ?? $0) < (pending[$1].index ?? $1) }) {
            let item = pending[i]
            if PlannerTools.isAside(item.name) { continue }
            guard let op = PlannerCapabilities.functionByName[item.name]?.previewOperation,
                  let first = item.arguments.firstIndex(where:{ !$0.isWhitespace }), item.arguments[first] == "{"
            else { break }
            result.append(#"{"after":"complete","steps":[{"op":"\#(op)","# + item.arguments[item.arguments.index(after:first)...])
            if !item.sealed || item.name == "reply" { break }
        }
        return result
    }
    var hasDrawing:Bool {
        guard !done, let i = firstContent else { return false }
        return PlannerCapabilities.functionByName[pending[i].name]?.previewOperation != nil && !pending[i].arguments.isEmpty
    }
    public init(api: ModelAPI) { self.api = api }
    init(api: ModelAPI, tools: Set<String>, actFormat:PlannerTools.ActFormat = .original) {
        self.actFormat = actFormat
        self.api = api
        self.tools = tools
        callMode = PlannerTools.CallMode(tools)
        if tools == PlannerTools.positionTools || tools == PlannerTools.positionTools.subtracting(["ask"]) {
            restrictedScope = .position
        }
        if tools == PlannerTools.inspectionTools { restrictedScope = .inspect }
    }

    /// Different calls may be interleaved. Commit all calls in output
    /// order, never arrival order. Indexes cannot alias a reasoning item.
    private mutating func bind(_ item:Map, index:Int?) throws -> Int {
        guard item["type"] as? String == "function_call",
              let name = item["name"] as? String, tools.contains(name),
              let id = item["id"] as? String, !id.isEmpty, id.utf8.count <= 256,
              let callID = item["call_id"] as? String, !callID.isEmpty, callID.utf8.count <= 256
        else { throw Self.refused }
        if let index {
            guard index < 256, !reasoning.contains(index),
                  !pending.contains(where:{ $0.index == index && $0.id != id }) else { throw Self.incomplete }
        }
        if let n = pending.firstIndex(where:{ $0.id == id }) {
            guard pending[n].name == name, pending[n].callID == callID,
                  index == nil || pending[n].index == nil || pending[n].index == index else { throw Self.incomplete }
            if let index { pending[n].index = index }
            return n
        }
        // "done" is an alternative to editing marks, never another edit.
        let anotherEdit = callMode == .review && name != "done" && pending.first?.name != "done"
        guard pending.count < 12, !pending.contains(where:{ $0.callID == callID || (index != nil && $0.index == index) }),
              pending.isEmpty || nativeFeed || anotherEdit else { throw Self.refused }
        pending.append(Pending(id:id,callID:callID,name:name,index:index))
        return pending.count - 1
    }

    private mutating func seal(_ value:Any?, at n:Int) throws {
        guard let final = value as? String, !final.isEmpty,
              pending[n].arguments.isEmpty || pending[n].arguments.utf8.elementsEqual(final.utf8)
        else { throw Self.incomplete }
        if pending[n].arguments.isEmpty {
            argumentBytes += final.utf8.count
            if nativeFeed { pending[n].unread = final }
        }
        guard argumentBytes <= 100_000 else { throw Self.malformed }
        pending[n].arguments = final
        pending[n].sealed = true
    }

    private mutating func acceptTool(_ root:Map, type:String) throws -> String? {
        switch type {
        case "response.completed":
            guard let response = root["response"] as? Map, response["status"] as? String == "completed",
                  let output = response["output"] as? [Map] else { throw Self.incomplete }
            guard reasoning.allSatisfy({ output.indices.contains($0) && output[$0]["type"] as? String == "reasoning" })
            else { throw Self.incomplete }
            var used = Set<Int>()
            for (index,item) in output.enumerated() where item["type"] as? String != "reasoning" {
                let n = try bind(item,index:index)
                guard used.insert(n).inserted, !streamedAct || PlannerTools.isAside(pending[n].name) ||
                      accepted.contains(where:{ !PlannerTools.isAside($0.name) }) || n == firstContent,
                      (item["status"] as? String ?? "completed") == "completed" else { throw Self.incomplete }
                try seal(item["arguments"],at:n)
                let p = pending[n]
                accepted.append(.init(id:p.callID,name:p.name,arguments:p.arguments))
            }
            guard !accepted.isEmpty, used.count == pending.count else { throw Self.incomplete }
            bill = Self.usage(response)
            if tools.contains(EntryRoute.select) {
                guard accepted.count == 1 else { throw Self.refused }
                text = try PlannerTools.quickResult(accepted[0].name,arguments:accepted[0].arguments)
            } else {
                (text,widths,callIssues) = try ToolAssembly.finish(accepted, reviewing: callMode == .review,
                                                                  scope: restrictedScope, offered: tools, actFormat:actFormat)
            }
            done = true
        case "response.output_item.added", "response.output_item.done":
            guard let item = root["item"] as? Map else { throw Self.malformed }
            if item["type"] as? String == "reasoning" {
                if let index = try Self.index(root["output_index"]) {
                    guard index < 256, !pending.contains(where:{ $0.index == index }) else { throw Self.incomplete }
                    reasoning.insert(index)
                }
                return nil
            }
            let added = type == "response.output_item.added"
            let n = try bind(item,index:Self.index(root["output_index"]))
            if added {
                guard (item["arguments"] as? String ?? "").isEmpty else { throw Self.incomplete }
            } else {
                guard (item["status"] as? String ?? "completed") == "completed" else { throw Self.incomplete }
                try seal(item["arguments"],at:n)
            }
        case "response.function_call_arguments.delta", "response.function_call_arguments.done":
            guard let id = root["item_id"] as? String, let n = pending.firstIndex(where:{ $0.id == id }),
                  (!pending[n].sealed || type == "response.function_call_arguments.done"),
                  root["name"] == nil || root["name"] as? String == pending[n].name,
                  root["call_id"] == nil || root["call_id"] as? String == pending[n].callID else { throw Self.incomplete }
            if let index = try Self.index(root["output_index"]) {
                guard index < 256, !reasoning.contains(index),
                      !pending.indices.contains(where:{ $0 != n && pending[$0].index == index }),
                      pending[n].index == nil || pending[n].index == index else { throw Self.incomplete }
                pending[n].index = index
            }
            if type == "response.function_call_arguments.done" {
                try seal(root["arguments"],at:n)
            } else {
                guard let chunk = root["delta"] as? String else { throw Self.malformed }
                argumentBytes += chunk.utf8.count
                guard argumentBytes <= 100_000 else { throw Self.malformed }
                pending[n].arguments += chunk
                if nativeFeed { pending[n].unread += chunk }
                if n == firstContent && pending[n].name == "act" {
                    streamedAct = true
                    text += chunk
                    return chunk
                }
            }
        case "response.incomplete", "response.failed", "response.cancelled", "response.canceled", "error",
             "response.refusal.delta", "response.refusal.done", "response.output_text.delta", "response.output_text.done":
            throw Self.incomplete
        default: break
        }
        return nil
    }
    /// Both HTTP and WebSocket walk the same ordered prefix. A second call
    /// can arrive first, but cannot move the cursor across a hole. Reading
    /// an aside consumes no position and a wait/invalid step closes the row.
    mutating func steps(_ delta:String?, reader:inout StepReader) -> [StepUpdate] {
        guard nativeFeed else { return delta.map { reader.append($0) } ?? [] }
        guard !stopped, !done else { return [] }
        var result = [StepUpdate]()
        while !stopped && stepCount < 12 {
            if reasoning.contains(nextOutput) { nextOutput += 1; continue }
            guard let n = pending.firstIndex(where:{ $0.index == nextOutput }) else { break }
            if PlannerTools.isAside(pending[n].name) {
                nextOutput += 1
                continue
            }
            guard pending[n].name == "act" else { stopped = true; break }
            let segment = pending[n].unread
            pending[n].unread = ""
            reader.native = true
            reader.compactAct = actFormat != .original
            if !segment.isEmpty && stepCount > 0 { result.append(.more(index:stepCount)) }
            for update in reader.append(segment) {
                guard !stopped, stepCount < 12 else { break }
                switch update {
                case .canExtend: break
                case .aim(_,let point): result.append(.aim(index:stepCount,point:point))
                case .more:
                    if stepCount > 0 { result.append(.more(index:stepCount)) }
                case .item(_,let declared,let data):
                    guard let row = try? JSONSerialization.jsonObject(with:data) as? Map,
                          let op = row["op"] as? String else { stopped = true; break }
                    if PlannerTools.isAside(op) { continue }
                    let chain = ToolAssembly.chainOps.contains(op)
                    let opening = op == PlannerCapabilities.immediateLaunch.name
                    guard chain || stepCount == 0 && opening else { stopped = true; break }
                    // StepReader checked the bytes and duplicate keys. Keep
                    // untrusted bridge frames on StepStream.decodeItem's path.
                    guard data.count <= 96_000, let proposal = try? PlanDecoder.decodeStep(row) else { stopped = true; break }
                    if chain {
                        let prefix = Proposal(early + [proposal],sequence:true)
                        guard (try? prefix.checkSequence(prefix:true)) != nil else { stopped = true; break }
                    }
                    let openingOnly = actFormat == .opening
                    if stepCount == 0 && chain && !openingOnly { result.append(.canExtend) }
                    result.append(.item(index:stepCount,sequence:stepCount > 0 || declared && chain,data:data))
                    early.append(proposal)
                    if !chain || openingOnly { stopped = true }
                }
            }
            guard pending[n].sealed else { break }
            // A scanner may elect to wait for a full object. Do not let
            // the next call jump ahead of an unannounced or rejected row.
            let prefix = pending.filter { ($0.index ?? Int.max) <= nextOutput && $0.sealed && $0.name == "act" }
                .sorted { ($0.index ?? 0) < ($1.index ?? 0) }
                .map { ModelReply.Call(id:$0.callID,name:$0.name,arguments:$0.arguments) }
            guard let result = try? ToolAssembly.finish(prefix,offered:tools,actFormat:actFormat),
                  result.widths.reduce(0,+) == stepCount,
                  result.issues.values.allSatisfy({ $0 == "invalid_note" }) else { stopped = true; break }
            nextOutput += 1
            reader = StepReader()
        }
        return result
    }
    public var complete: Bool { done }
    var finalID: String? { done ? responseID : nil }

    private static func read(_ payload: Data) throws -> Map {
        guard payload.count <= 2_000_000, (try? PlanSyntax.check(payload)) != nil,
              let object = try? JSONSerialization.jsonObject(with: payload) as? Map else {
            throw malformed
        }
        if object["error"] != nil && !(object["error"] is NSNull) { throw refused }
        return object
    }
    private static func assistant(_ packet: Map) throws {
        if let role = packet["role"], role as? String != "assistant" { throw refused }
        if let calls = packet["tool_calls"], !(calls is NSNull), (calls as? [Any])?.isEmpty != true { throw refused }
        for key in ["function_call", "refusal"] {
            if let value = packet[key], !(value is NSNull) { throw refused }
        }
    }
    private static func index(_ value: Any?) throws -> Int? {
        guard let value else { return nil }
        guard let number = try? Fields.numeric(value), let index = Int(exactly:number), index >= 0 else { throw malformed }
        return index
    }
    /// Reasoning may be a separate output item. Only one assistant message
    /// and one text block can supply the plan, even across fragmented SSE.
    private mutating func identifyMessage(_ id: Any?, index: Any?, block: Any? = nil) throws {
        if let id {
            guard let value = id as? String, !value.isEmpty, messageID == nil || messageID == value else {
                throw Self.incomplete
            }
            messageID = value
        }
        if let index = try Self.index(index) {
            guard outputIndex == nil || outputIndex == index else { throw Self.incomplete }
            outputIndex = index
        }
        if let block = try Self.index(block), block != 0 { throw Self.incomplete }
    }
    private static func usage(_ object: Map) -> ModelUsage? {
        guard let u = object["usage"] as? Map,
            let input = (u["input_tokens"] ?? u["prompt_tokens"]) as? Int,
            let output = (u["output_tokens"] ?? u["completion_tokens"]) as? Int,
            input >= 0, output >= 0
        else { return nil }
        let details = (u["input_tokens_details"] ?? u["prompt_tokens_details"]) as? Map
        let cached = (details?["cached_tokens"] ?? u["prompt_cache_hit_tokens"]) as? Int
        let writes = details?["cache_write_tokens_details"] as? Map
        let short = min(max(0,writes?["ttl_30m_tokens"] as? Int ?? 0),100_000_000)
        let long = min(max(0,writes?["ttl_12h_tokens"] as? Int ?? 0),100_000_000)
        return ModelUsage(input:input,output:output,cached:cached ?? 0,
                          cacheWrites:details?["cache_write_tokens"] as? Int ?? (short + long),
                          extendedWrites:long)
    }
    private static func unwrap(_ root: Map) throws -> String {
        guard root["status"] as? String == "completed", let list = root["output"] as? [Map] else { throw incomplete }
        var strings = [String]()
        for item in list {
            if item["type"] as? String == "reasoning" { continue }
            try assistant(item)
            guard item["type"] as? String == "message",
                (item["status"] as? String ?? "completed") == "completed",
                let blocks = item["content"] as? [Map]
            else { throw refused }
            for block in blocks {
                guard block["type"] as? String == "output_text", let s = block["text"] as? String else { throw refused }
                strings.append(s)
            }
        }
        guard strings.count == 1, let content = strings.first, !content.isEmpty else { throw incomplete }
        return content
    }
    public static func full(_ payload: Data, api: ModelAPI) throws -> ModelReply {
        try full(payload,api:api,tools:[])
    }
    static func full(_ payload: Data, api: ModelAPI, tools: Set<String>, actFormat:PlannerTools.ActFormat = .original) throws -> ModelReply {
        let root = try read(payload)
        if api == .responses, !tools.isEmpty {
            var accumulator = Self(api:api,tools:tools,actFormat:actFormat)
            _ = try accumulator.acceptTool(["response":root],type:"response.completed")
            return try accumulator.finish()
        }
        let content: String
        switch api {
        case .responses: content = try unwrap(root)
        case .chat:
            guard let choices = root["choices"] as? [Map], choices.count == 1, let first = choices.first,
                first["finish_reason"] as? String == "stop", let message = first["message"] as? Map,
                let body = message["content"] as? String, !body.isEmpty
            else { throw incomplete }
            try assistant(message)
            if let index = try index(first["index"]), index != 0 { throw malformed }
            content = body
        }
        return ModelReply(content, usage: usage(root))
    }
    @discardableResult public mutating func accept(event: String) throws -> String? {
        if event.trimmed.isEmpty { return nil }
        var deltaText: String?
        if done {
            // Only a tool transaction has a stable call identity after
            // completion. A second unbound text terminal is ambiguous.
            guard !tools.isEmpty, let finalEvent, finalEvent.utf8.elementsEqual(event.utf8) else { throw Self.malformed }
            return nil
        }
        events += 1
        bytes += event.utf8.count
        guard events <= 18000, bytes <= 8_000_000 else { throw Self.malformed }
        defer {
            if done {
                finalEvent = event
                seen.removeAll()
            }
        }
        if event.trimmed == "[DONE]" {
            guard api == .chat, stop else { throw Self.incomplete }
            done = true
            return nil
        }
        let root = try Self.read(Data(event.utf8))
        switch api {
        case .responses:
            guard let type = root["type"] as? String else { throw Self.malformed }
            if let index = try Self.index(root["sequence_number"]) {
                if let prior = seen[index] {
                    let identified = (root["item_id"] as? String)?.isEmpty == false && root["output_index"] != nil
                    guard (!tools.isEmpty || identified), prior.utf8.elementsEqual(event.utf8) else { throw Self.malformed }
                    return nil
                }
                if let lastIndex, index <= lastIndex { throw Self.malformed }
                lastIndex = index
                seen[index] = event
            }
            try identify(root["response_id"])
            if let message = root["response"] as? Map { try identify(message["id"]) }
            if !tools.isEmpty { return try acceptTool(root,type:type) }
            switch type {
            case "response.output_item.added", "response.output_item.done":
                guard let item = root["item"] as? Map else { throw Self.malformed }
                if item["type"] as? String == "reasoning" { break }
                guard item["type"] as? String == "message" else { throw Self.refused }
                try Self.assistant(item)
                try identifyMessage(item["id"], index:root["output_index"])
            case "response.output_text.delta":
                try identifyMessage(root["item_id"], index:root["output_index"], block:root["content_index"])
                guard let chunk = root["delta"] as? String else { throw Self.malformed }
                text += chunk
                deltaText = chunk
            case "response.output_text.done":
                try identifyMessage(root["item_id"], index:root["output_index"], block:root["content_index"])
                if let final = root["text"] as? String, !text.isEmpty, !text.utf8.elementsEqual(final.utf8) {
                    throw Self.incomplete
                }
            case "response.completed":
                guard let response = root["response"] as? Map else { throw Self.incomplete }
                let all = try Self.unwrap(response)
                if let items = response["output"] as? [Map] {
                    for (i, item) in items.enumerated() where item["type"] as? String == "message" {
                        try identifyMessage(item["id"], index:i)
                    }
                }
                guard text.isEmpty || text.utf8.elementsEqual(all.utf8) else { throw Self.incomplete }
                text = all
                bill = Self.usage(response)
                done = true
            case "response.incomplete", "response.failed", "response.cancelled", "response.canceled", "error",
                "response.refusal.delta", "response.refusal.done", "response.function_call_arguments.delta":
                throw Self.incomplete
            default: break
            }
        case .chat:
            try identify(root["id"])
            if let u = Self.usage(root) { bill = u }
            guard let list = root["choices"] as? [Map], list.count <= 1 else { throw Self.malformed }
            if let choice = list.first {
                guard !stop, (try Self.index(choice["index"]) ?? 0) == 0 else { throw Self.malformed }
                if let reason = choice["finish_reason"], !(reason is NSNull) {
                    guard reason as? String == "stop" else { throw Self.incomplete }
                    stop = true
                }
                if let raw = choice["delta"] {
                    guard let delta = raw as? Map else { throw Self.malformed }
                    try Self.assistant(delta)
                    if let value = delta["content"], !(value is NSNull) {
                        guard let chunk = value as? String else { throw Self.malformed }
                        text += chunk
                        deltaText = chunk
                    }
                }
            }
        }
        guard text.utf8.count <= 100_000 else { throw Self.malformed }
        return deltaText
    }
    private mutating func identify(_ id: Any?) throws {
        guard let id else { return }
        guard let value = id as? String, !value.isEmpty, responseID == nil || responseID == value else { throw Self.incomplete }
        responseID = value
    }
    public func finish() throws -> ModelReply {
        guard done, !text.trimmed.isEmpty else { throw Self.incomplete }
        var reply = ModelReply(text, usage:bill)
        if argumentBytes <= 100_000 {
            reply.calls = accepted
            reply.callWidths = widths
            reply.callIssues = callIssues
        }
        return reply
    }
    /// Shows only a short, quoted title as progress. It is never fed back as an instruction.
    public var preview: String {
        if let range = text.range(of: #""title"\s*:\s*"[^"\\]{1,70}""#, options: .regularExpression),
            let start = text[range].firstIndex(of: ":")
        {
            return String(text[text.index(after: start)..<range.upperBound]).trimmed.unquoted
        }
        return "已收到 \(text.count) 个字符"
    }
}
