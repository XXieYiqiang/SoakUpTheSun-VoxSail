import Foundation

public struct SailError: LocalizedError, Sendable, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum DriveMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case review, coach, automatic
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .review: return "逐步确认"
        case .coach: return "只做指引"
        case .automatic: return "自动操作"
        }
    }
    public var symbol: String {
        switch self {
        case .review: return "hand.raised"
        case .coach: return "scope"
        case .automatic: return "cursorarrow.motionlines"
        }
    }
    public var hint: String {
        switch self {
        case .review: return "先看目标和动作，确认后执行这一步"
        case .coach: return "只在屏幕上标出位置，由你动手"
        case .automatic: return "直接执行明确要求的动作，包括搜索、发送和删除，不再逐步询问"
        }
    }
}

public enum PenStyle: String, Sendable, CaseIterable, Codable { case ring, box, pointer, line, label }

/// Stable sRGB swatches shared by the shell, the overlay and exported marks.
/// The rendered page must not depend on the current window's appearance.
package enum SailRGB {
    package static let deep: UInt32 = 0x181B23
    package static let mist: UInt32 = 0x99ACC5
    package static let tide: UInt32 = 0x315DDF
    package static let sky: UInt32 = 0x428AFF
    package static let lagoon: UInt32 = 0x087F74
    package static let sunset: UInt32 = 0xFFBB6C
    package static let amber: UInt32 = 0xAB5F16
    package static let rose: UInt32 = 0xC83F4C
}

/// A named sRGB swatch. The wire name also identifies the colour in
/// previously saved pins. Only the catalogue can construct a new swatch.
public struct InkColor: RawRepresentable, Sendable, Hashable, CaseIterable, Codable {
    public let rawValue: String
    public let rgb: UInt32
    package let paletteLabel: String
    package var backgroundLabel: String { self == .auto ? "跟随笔色" : paletteLabel }
    public var letterColor: Self { InkContrast.text(on: self) }

    private init(_ name: String, _ rgb: UInt32, _ label: String) {
        rawValue = name
        self.rgb = rgb
        paletteLabel = label
    }

    public static let auto = Self("auto", SailRGB.tide, "自动")
    public static let blue = Self("blue", SailRGB.sky, "蓝色")
    public static let violet = Self("violet", 0x6849C5, "紫色")
    public static let green = Self("green", 0x54D397, "绿色")
    public static let mint = Self("mint", SailRGB.lagoon, "深青色")
    public static let yellow = Self("yellow", 0xFFDA69, "黄色")
    public static let orange = Self("orange", SailRGB.sunset, "橙色")
    public static let amber = Self("amber", SailRGB.amber, "琥珀色")
    public static let pink = Self("pink", 0xFF7FB5, "粉色")
    public static let red = Self("red", 0xFF6962, "红色")
    public static let rose = Self("rose", SailRGB.rose, "玫瑰红")
    public static let white = Self("white", 0xFFFFFF, "白色")
    public static let gray = Self("gray", SailRGB.mist, "灰色")
    public static let black = Self("black", SailRGB.deep, "黑色")

    /// Only the colour families define ordering. Iteration, contrast,
    /// menus, validation and model schemas all consume this same sequence.
    package struct Family: Sendable {
        package let title: String
        package let colors: [InkColor]
    }
    package static let families: [Family] = [
        Family(title: "默认", colors: [.auto]),
        Family(title: "冷色", colors: [.blue, .violet, .green, .mint]),
        Family(title: "暖色", colors: [.yellow, .orange, .amber, .pink, .red, .rose]),
        Family(title: "中性色", colors: [.white, .gray, .black])
    ]
    public static let allCases: [Self] = families.flatMap(\.colors)
    public static var palette: [Self] { allCases }
    static let wireNames = allCases.map(\.rawValue)
    static let backgroundNames = ["none"] + wireNames
    private static let named = Dictionary(uniqueKeysWithValues: allCases.map { ($0.rawValue, $0) })

    public init?(rawValue: String) {
        guard let value = Self.named[rawValue] else { return nil }
        self = value
    }

    public init(from decoder: Decoder) throws {
        let source = try decoder.singleValueContainer()
        let name = try source.decode(String.self)
        guard let value = Self(rawValue: name) else {
            throw DecodingError.dataCorruptedError(in: source, debugDescription: "无效的标注颜色。")
        }
        self = value
    }

    public func encode(to encoder: Encoder) throws {
        var output = encoder.singleValueContainer()
        try output.encode(rawValue)
    }
}

public enum PinLifetime: String, Codable, Sendable { case brief, reading, pinned }

/// Full-size points drive both layout and the model's integer choices.
/// Keep the persisted spelling separate from the visible localized name.
public struct LetterSize: RawRepresentable, Hashable, Codable, Sendable, CaseIterable {
    public let rawValue: String
    package let points: Int
    package let title: String
    package var compactLabel: String { self == .auto ? title : String(points) }
    package var optionLabel: String { self == .auto ? title : "\(title) \(points) 磅" }

    private init(_ name: String, _ points: Int, _ title: String) {
        rawValue = name
        self.points = points
        self.title = title
    }
    public static let auto = Self("auto", 0, "自动")
    public static let small = Self("small", 14, "小号")
    public static let normal = Self("normal", 16, "常规")
    public static let large = Self("large", 20, "大号")
    public static let huge = Self("huge", 26, "特大")

    public static let allCases: [Self] = [auto, small, normal, large, huge].sorted { $0.points < $1.points }
    static let wirePoints = allCases.map(\.points)
    static let wireDescription = "字号用点数。" + allCases.map {
        "\($0.points) " + ($0 == .auto ? "按排版与画面占比适配" : $0.title)
    }.joined(separator:"，") + "。"
    static let byPoints = Dictionary(uniqueKeysWithValues: allCases.map { ($0.points, $0) })
    private static let named = Dictionary(uniqueKeysWithValues: allCases.map { ($0.rawValue, $0) })

    public init?(rawValue: String) {
        guard let value = Self.named[rawValue] else { return nil }
        self = value
    }

    public init(from decoder: Decoder) throws {
        let source = try decoder.singleValueContainer()
        if let name = try? source.decode(String.self), let value = Self(rawValue: name) {
            self = value
        } else if let points = try? source.decode(Int.self), let value = Self.byPoints[points] {
            self = value
        } else {
            throw DecodingError.dataCorruptedError(in: source, debugDescription: "无效的标注字号。")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var output = encoder.singleValueContainer()
        try output.encode(rawValue)
    }
}

public struct Pin: Identifiable, Hashable, Sendable, Codable {
    public var id: String
    public var area: Patch
    public var style: PenStyle
    public var ink: InkColor
    public var caption: String
    public var origin: Spot?
    public var path: [Spot] = []
    public var lifetime: PinLifetime = .reading
    public var lettering: LetterSize = .normal
    public var attachedTo: String?
    public var background: Bool = true
    public var plate:InkColor?
    public var plateInk:InkColor { (plate == .auto ? nil : plate) ?? ink }
    public var captionInk:InkColor { background ? plateInk.letterColor : ink }
    public init(
        area: Patch, caption: String = "", style: PenStyle = .ring, ink: InkColor = .blue,
        origin: Spot? = nil, id: String = UUID().uuidString
    ) {
        self.id = id
        self.area = area
        self.caption = caption
        self.style = style
        self.ink = ink
        self.origin = origin
    }
}

public enum Press: String, Codable, CaseIterable, Sendable {
    case single, double, secondary
    public var title: String {
        switch self {
        case .single: return "点按"
        case .double: return "双击"
        case .secondary: return "右键点按"
        }
    }
}

public enum AnnotationChange: Hashable, Sendable {
    case caption(id: String, line: Int?, value: String)
    case edit(id: String, patch: CaptionPatch)
    case relocate(id: String, center: Spot)
    case style(id: String?, color: InkColor?, size: LetterSize?, background: Bool?, plate:InkColor? = nil)

    var textTarget: String? {
        switch self {
        case .caption(let id, _, _), .edit(let id, _): return id
        default: return nil
        }
    }
}
public enum HeldInput: Hashable, Sendable {
    case combo(Chord)
    case modifier(Chord.Modifier)
    case button(Press, Spot)
    public func permitsFollowing(_ action:SailAction) -> Bool {
        switch (self,action) {
        case (_, .releasePressed), (.button(.single,_), .hover), (.button(.secondary,_), .hover),
             (.modifier, .click(_, .single)): return true
        default: return false
        }
    }
    public var label: String {
        switch self {
        case .combo(let c): return c.display
        case .modifier(let m): return m.glyph
        case .button(let side, _): return side == .secondary ? "鼠标右键" : "鼠标左键"
        }
    }
}
/// No shell, generated URLs, scripting or file-system operations in the action language.
public enum SailAction: Hashable, Sendable {
    case launch(String)
    case webSearch(BrowserSearch)
    case visit(WebsiteVisit)
    case otherWindow
    case manageWorkspace
    case click(Spot, Press)
    case modifiedClick(Spot, [Chord.Modifier])
    case hold(HeldInput, Int)
    case sustain(HeldInput)
    case releasePressed
    case hover(Spot)
    case drag(Spot, Spot)
    case scroll(Int, Spot?)
    case text(String)
    case key(Chord)
    case pause(Int)
    case awaitChange(Int)
    case revise(AnnotationChange)
    case recall
    case recallMark(String)
    case compareHistory([Int])
    case handoff(String)
    case verifyIntent(String)
    case paint([Pin], replace: Bool, follow: Bool)
    case erase(String?)
    case zoom(Patch)
    case inspectHistory(Int)
    case display(Int)
    case ask(String)
    case answer(String)

    public var label: String {
        switch self {
        case .launch(let name): return "打开 " + name
        case .webSearch(let request): return request.label
        case .visit(let site): return "在默认浏览器打开 " + site.host
        case .manageWorkspace: return "管理应用与窗口"
        case .otherWindow: return "切换到同一应用的上一个窗口"
        case .click(let p, let type): return type.title + " " + p.label
        case .modifiedClick(let p, let mods): return mods.map(\.glyph).joined() + " 点按 " + p.label
        case .hold(let input, let ms): return "按住 " + input.label + String(format: " %.1f 秒", Double(ms) / 1000)
        case .sustain(let input): return "跨轮按住 " + input.label + "（最多 8 秒）"
        case .releasePressed: return "松开助手按住的键或按钮"
        case .awaitChange: return "等待屏幕更新"
        case .revise: return "调整标注"
        case .recall: return "重看上次的说明"
        case .recallMark(let id): return "重看标注「\(id)」"
        case .compareHistory(let numbers): return "对比画面 " + numbers.map(String.init).joined(separator: "、")
        case .handoff(let text), .verifyIntent(let text): return text
        case .hover(let p): return "指向 " + p.label
        case .drag(let a, let b): return "从 \(a.label) 拖到 \(b.label)"
        case .scroll(let lines, _): return "向\(lines < 0 ? "下" : "上")滚动 \(lines.magnitude) 行"
        case .text(let text): return "输入「" + String(text.prefix(80)) + (text.count > 80 ? "…" : "") + "」"
        case .key(let chord): return "按下 " + chord.display
        case .pause(let ms): return String(format: "等待 %.1f 秒", Double(ms) / 1000)
        case .paint(let pins, _, _):
            return "标注 "
                + (pins.compactMap { $0.caption.isEmpty ? nil : $0.caption }.joined(separator: "、").nilIfEmpty
                    ?? "\(pins.count) 处")
        case .erase(let id): return id == nil ? "清除所有标注" : "移除标注"
        case .zoom: return "放大查看局部"
        case .inspectHistory(let index): return "回看第 \(index) 步的画面"
        case .display(let index): return "查看第 \(index) 块屏幕"
        case .ask(let s), .answer(let s): return s
        }
    }
    public var point: Spot? {
        switch self {
        case .sustain(.button(_, let p)), .hold(.button(_, let p), _), .modifiedClick(let p, _), .click(let p, _),
            .hover(let p), .drag(let p, _):
            return p
        case .scroll(_, let p): return p
        default: return nil
        }
    }
    public var opensApplication: Bool {
        switch self {
        case .launch, .webSearch, .visit: return true
        default: return false
        }
    }
    public var changesDesktop: Bool {
        switch self {
        case .launch, .webSearch, .visit, .otherWindow, .manageWorkspace, .click, .modifiedClick, .hold, .sustain, .hover, .drag, .scroll, .text, .key: return true
        default: return false
        }
    }
    public var icon: String {
        switch self {
        case .launch: return "macwindow"
        case .webSearch: return "magnifyingglass"
        case .visit: return "globe"
        case .manageWorkspace: return "macwindow.badge.plus"
        case .otherWindow: return "macwindow.on.rectangle"
        case .click, .modifiedClick: return "cursorarrow.click"
        case .hold, .sustain: return "hand.point.up.left"
        case .releasePressed: return "hand.raised"
        case .awaitChange: return "hourglass"
        case .revise, .recall, .recallMark: return "pencil.and.outline"
        case .hover: return "cursorarrow"
        case .drag: return "arrow.up.left.and.down.right"
        case .scroll: return "arrow.up.arrow.down"
        case .text: return "text.cursor"
        case .key: return "command"
        case .pause: return "clock"
        case .paint: return "pencil.tip"
        case .erase: return "eraser"
        case .zoom: return "plus.magnifyingglass"
        case .inspectHistory, .compareHistory: return "clock.arrow.circlepath"
        case .handoff: return "hand.tap"
        case .verifyIntent: return "hand.raised"
        case .display: return "display"
        case .ask: return "questionmark.bubble"
        case .answer: return "checkmark"
        }
    }
}

/// A visual model can describe an outcome. It cannot provide an input receipt.
enum ReplyOutcome: String, CaseIterable, Sendable {
    case answer, satisfied, blocked
}

public struct PlanItem: Hashable, Sendable {
    public var action: SailAction
    public var reason: String
    public var needsPermission: Bool
    public var target: String?
    package var browserNavigation: BrowserNavigation?
    /// Local delivery hints. Neither is accepted from the model's wire format.
    package var reuseLinkTab = false
    package var verifySearchTab = false
    // The lightweight planner can pick a named application without a
    // visual frame. Only that proposal may reuse a matching speech vote.
    var selectedApplication = false
    package var destinationWindow: UInt32?
    /// Set only by the on-device resolver. A disappeared accessibility
    /// target must never turn into a coordinate-only tap.
    package var requiresNativePress = false
    package var requiresMenuPress = false
    public var replyPin: Pin?
    public var isFinding = false
    var replyOutcome: ReplyOutcome?
    var passiveWait = false
    // Bound locally after an incomplete assignment, never decoded from a tool call.
    var clarificationFor: UUID?
    public init(_ action: SailAction, reason: String = "", needsPermission: Bool = false, target: String? = nil) {
        self.action = action
        self.reason = reason
        self.needsPermission = needsPermission
        self.target = target
    }
}

public struct WordBox: Sendable, Hashable {
    public var text: String
    public var area: Patch
    public var requiresReview: Bool
    public init(_ text: String, _ area: Patch, requiresReview: Bool = false) {
        self.text = text
        self.area = area
        self.requiresReview = requiresReview
    }
}

extension Spot {
    public var label: String { String(format: "(%.0f%%, %.0f%%)", x * 100, y * 100) }
}
extension String {
    public var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    public var nilIfEmpty: String? { isEmpty ? nil : self }
    public var normalized: String {
        folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "zh_CN")
        )
        .components(separatedBy: .whitespacesAndNewlines).joined().lowercased()
    }
    public func hasAny(_ words: [String]) -> Bool { words.contains(where: contains) }
}
