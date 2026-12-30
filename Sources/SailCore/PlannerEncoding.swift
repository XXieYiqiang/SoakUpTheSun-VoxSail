import Foundation

/// Stable order on both transports. Only the schema's "properties" dictionaries
/// need a non-lexical order. Large input arrays and image strings still take
/// Foundation's single pass. No textual replacements inside user content.
enum PlannerEncoding {
    typealias Map = [String:Any]
    private static let priority = [
        "after", "sequence", "steps", "op", "shape", "id", "at", "end", "rect", "origin",
        "parent", "ink", "size", "background", "life", "text", "path", "memo", "title"
    ]
    private static let rank = Dictionary(uniqueKeysWithValues: priority.enumerated().map { ($0.element, $0.offset) })
    static func order(_ fields: Map) -> [String] {
        fields.keys.sorted {
            let a = rank[$0] ?? Int.max, b = rank[$1] ?? Int.max
            return a == b ? $0 < $1 : a < b
        }
    }

    private static let options: JSONSerialization.WritingOptions = [.sortedKeys,.withoutEscapingSlashes,.fragmentsAllowed]

    /// A private transport may translate its local Chat envelope to native
    /// Responses functions. Plain Chat and Responses requests use the same
    /// declarative JSON actions without introducing provider-specific tools.
    struct Selection: Sendable {
        enum Format: Sendable { case json(ModelAPI), functions }
        let format: Format
        let scope: PlannerTools.Scope?
        let editable: Bool
        let workspace: WorkspaceTools
        let pages: [(id: Int, app: String)]
        private let openingOnly: Bool
        private let redirect: Bool

        var native: Bool {
            if case .functions = format { return true }
            return false
        }

        init(_ context: PlanningContext?, settings: ModelSettings, hasTurn: Bool, nativeTools: Bool,
             specialized: Bool, inspecting: Bool) {
            let index = context.map { PageHistory.index($0) } ?? []
            guard let context, settings.privateSession, hasTurn, settings.share == .picture,
                  context.scene.image != nil, context.trip.mode == .automatic, !specialized,
                  !context.duringSpeech || nativeTools else {
                pages = index.map { ($0.id, $0.app) }
                openingOnly = false
                redirect = false
                format = .json(settings.api)
                scope = nil
                editable = false
                workspace = []
                return
            }
            format = nativeTools ? .functions : .json(settings.api)
            // A capture of the current screen may already have been filed.
            // Derive the menu and the transmitted page IDs from one index.
            pages = index.compactMap { page in
                if nativeTools && (page.time >= context.scene.taken || !page.availableLocally
                    || !(1...10000).contains(page.id)) { return nil }
                return (page.id, page.app)
            }
            openingOnly = nativeTools && !inspecting && context.duringSpeech && Self.singleOpening(context)
            if let review = context.markReview {
                scope = review == .tidy ? .tidy : .review
                editable = true
            } else if inspecting {
                scope = .inspect
                editable = false
            } else {
                scope = pages.isEmpty ? .screen : .history
                editable = context.markup.contains { $0.monitor == context.scene.monitor && !$0.hidden }
            }
            redirect = nativeTools && context.automaticOperation && !inspecting && !openingOnly &&
                context.markReview == nil && context.trip.screenWait.redirect(on: context.scene)
            workspace = nativeTools && !inspecting ? .available(in: context) : []
        }

        // Only withhold bookkeeping for a self-contained first gesture.
        // A revision with another clause, a named task or an unknown verb
        // retains the full menu. This never authorizes the gesture.
        private static func singleOpening(_ context: PlanningContext) -> Bool {
            let trip = context.trip, goal = trip.goal
            guard trip.steps.isEmpty, trip.notes.isEmpty, !trip.planFirst, context.pages.isEmpty,
                  context.markup.isEmpty, !context.resumingElsewhere, !context.retryingPlan,
                  goal.count <= 160, !goal.contains(where: \.isNewline), !LiveRevision.literal(goal),
                  !goal.normalized.hasAny(["记","命名","名字","名称","标题","任务","叫做","名为","备忘",
                                           "再","然后","并","之后","同时","顺便","memo","note","task","name","title","remember"]),
                  let commands = try? Commands.parse(ForecastGoal.key(goal)), commands.count == 1,
                  let command = commands.first else { return false }
            switch command {
            case .locate(_, .click), .locate(_, .hover): return true
            case .direct(let item):
                switch item.action {
                case .click, .hover, .scroll: return true
                default: return false
                }
            default: return false
            }
        }

        func attach(to packet: inout Map) {
            guard let scope else { return }
            packet["visual_tools"] = scope.rawValue
            if redirect { packet["alternate_route"] = true }
            if openingOnly { packet["opening_only"] = true }
            if editable { packet["editable_marks"] = true }
            if !workspace.isEmpty { packet["workspace_tools"] = workspace.rawValue }
        }
    }

    /// A single, immutable request. HTTP uses the bytes, a socket can add
    /// its lane and parent to the same fields without decoding the image.
    /// No user payload is retained by the tool catalog.
    struct Request {
        let fields: Map
        let menu: PlannerTools.Menu?
        let data: Data

        init(_ fields: Map, menu: PlannerTools.Menu?) throws {
            self.fields = fields
            self.menu = menu
            data = try encode(fields, menu: menu)
        }
    }

    static func encode(_ body: Map, menu: PlannerTools.Menu? = nil) throws -> Data {
        var fields = body
        let schema: Data
        if let menu {
            guard fields["tools"] == nil else { throw ProposalError("规划请求重复指定了工具。") }
            guard let ordered = menu.ordered else {
                fields["tools"] = menu.definitions
                return try JSONSerialization.data(withJSONObject: fields, options: options)
            }
            schema = ordered
        } else {
            guard let tools = fields["tools"] as? [Map], let ordered = try orderedSchema(tools) else {
                return try JSONSerialization.data(withJSONObject: fields, options: options)
            }
            fields.removeValue(forKey: "tools")
            schema = ordered
        }
        var data = try JSONSerialization.data(withJSONObject: fields, options: options)
        guard data.last == 125 else { throw ProposalError("规划请求无法编码。") }
        data.removeLast()
        if !fields.isEmpty { data.append(44) }
        data.append(contentsOf: "\"tools\":".utf8)
        data.append(schema)
        data.append(125)
        return data
    }

    static func orderedSchema(_ tools: [Map]) throws -> Data? {
        guard !tools.isEmpty else { return nil }
        // The catalog is mostly short ASCII keys, plain strings and integer
        // constraints. Avoid a Foundation encoder and a temporary Data per
        // scalar. Escaped or unfamiliar values retain Foundation's encoding.
        var bytes = [UInt8]()
        bytes.reserveCapacity(tools.count * 1024)
        func quoted(_ text: String) throws {
            if text.utf8.contains(where: { $0 < 32 || $0 == 34 || $0 == 92 }) {
                bytes.append(contentsOf: try JSONSerialization.data(withJSONObject: text, options: options))
            } else {
                bytes.append(34)
                bytes.append(contentsOf: text.utf8)
                bytes.append(34)
            }
        }
        func append(_ value: Any, properties: Bool = false) throws {
            if let text = value as? String {
                try quoted(text)
            } else if type(of: value) == Int.self, let integer = value as? Int {
                bytes.append(contentsOf: String(integer).utf8)
            } else if type(of: value) == Bool.self, let flag = value as? Bool {
                bytes.append(contentsOf: (flag ? "true" : "false").utf8)
            } else if let map = value as? Map {
                bytes.append(123)
                let keys = properties ? order(map) : map.keys.sorted()
                for (i, key) in keys.enumerated() {
                    guard let part = map[key] else { continue }
                    if i > 0 { bytes.append(44) }
                    try quoted(key)
                    bytes.append(58)
                    try append(part, properties: key == "properties")
                }
                bytes.append(125)
            } else if let array = value as? [Any] {
                bytes.append(91)
                for (i, part) in array.enumerated() {
                    if i > 0 { bytes.append(44) }
                    try append(part)
                }
                bytes.append(93)
            } else {
                bytes.append(contentsOf: try JSONSerialization.data(withJSONObject: value, options: options))
            }
        }
        try append(tools)
        return Data(bytes)
    }
}
