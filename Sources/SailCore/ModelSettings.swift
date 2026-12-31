import Combine
import Foundation

public enum ModelAPI: String, Codable, CaseIterable, Identifiable, Sendable {
    case responses, chat
    public var id: Self { self }
    public var title: String { self == .responses ? "Responses" : "Chat Completions" }
    public var path: String { self == .responses ? "responses" : "chat/completions" }
}
public enum ScreenSharing: String, Codable, CaseIterable, Identifiable, Sendable {
    case labels, picture
    public var id: Self { self }
    public var title: String { self == .labels ? "仅识别文字" : "整屏图像" }
    public var summary: String {
        switch self {
        case .labels: return "将本机在整屏识别出的文字、位置和前台应用名交给模型，不发送图片。"
        case .picture: return "发送选中屏幕的截图和前台应用名。根据下方设置，也可能附带识别文字。截图可能包含其他窗口及通知。"
        }
    }
}

public struct ModelSettings: Equatable, Codable, Sendable {
    var custom: ModelTuning?
    public var enabled = false
    public var account: UUID?
    public var api: ModelAPI = .responses
    public var base = "https://api.openai.com/v1"
    public var model = "gpt-4.1-mini"
    public var streaming = true
    public var share: ScreenSharing = .labels
    public var history = false
    public var notes = ""
    public var maxSide = 1536
    public var outputLimit = 2048
    public var inputRate: Double = 0
    public var outputRate: Double = 0
    public var allowance: Double = 0
    public var dailyLimit = 60
    public var totalLimit = 0.0
    public init() {}

    /// This sentinel is only consumed by a local transport. It is not an HTTP endpoint.
    public static let onDeviceBase = "voxsail-local://vision"
    public var onDevice: Bool { base == Self.onDeviceBase }
    static let sessionBase = "voxsail-session://navigator"
    var privateSession: Bool { base == Self.sessionBase }
    var controlledTransport: Bool { privateSession || onDevice }
    static func forSession() -> Self {
        var options = Self.offline(share:.picture)
        options.enabled = true
        options.base = sessionBase
        options.history = true
        options.outputLimit = 1536
        options.dailyLimit = 2000
        options.tuning.controls = false
        options.tuning.contextLimit = 24576
        return options
    }
    public static func offline(share: ScreenSharing = .labels) -> Self {
        var options = Self()
        options.base = onDeviceBase
        options.api = .chat
        options.streaming = false
        options.model = "vl"
        options.share = share
        options.outputLimit = 512
        options.tuning.controls = true
        options.tuning.contextLimit = 16384
        return options
    }
    public var serviceTitle: String { privateSession ? "规划 API" : onDevice ? "本机视觉 · Qwen3-VL 4B" : model }
    public func endpoint() throws -> URL {
        if controlledTransport {
            guard account == nil, api == .chat, model == "vl", !streaming,
                !tuning.priority, !tuning.socket, tuning.retryDelay == 0,
                tuning.first == .automatic, tuning.subsequent == .automatic,
                let url = URL(string: base + "/v1/chat/completions")
            else { throw SailError("本机视觉使用固定的离线通道，请重新选择预设。") }
            return url
        }
        if account != nil {
            guard api == .responses, base == PlanOrigin.resource, streaming else {
                throw SailError("订阅登录仅允许向 OpenAI 官方 Responses 接口发送流式请求。")
            }
        }
        let raw = base.trimmed
        guard (1...380).contains(raw.utf8.count), !raw.contains(where: { $0.isWhitespace || $0 == "\\" || $0 == "%" }),
            var parts = URLComponents(string: raw), let host = parts.host, !host.isEmpty,
            parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
            !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
            parts.port.map({ (1...65535).contains($0) }) ?? true,
            parts.scheme?.lowercased() == "https" || (parts.scheme?.lowercased() == "http" && Self.loopback(host))
        else {
            throw SailError("请填写不含密钥、参数或账号的 HTTPS 基础地址。本机可用 http://127.0.0.1。")
        }
        parts.scheme = parts.scheme?.lowercased()
        parts.host = host.lowercased()
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        if !parts.path.hasSuffix("/" + api.path) {
            if parts.path.hasSuffix("/chat/completions") || parts.path.hasSuffix("/responses") {
                throw SailError("地址的结尾与选定的接口不一致。")
            }
            parts.path += "/" + api.path
        }
        guard let url = parts.url else { throw SailError("模型地址无法识别。") }
        return url
    }
    public static func loopback(_ host: String) -> Bool {
        ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host.lowercased())
    }
    public var credentialScope: String? { controlledTransport ? nil : try? endpoint().absoluteString }
    public func validate(key: String) throws {
        let url = try endpoint()
        try checkTuning()
        if controlledTransport {
            guard key.isEmpty, inputRate == 0, outputRate == 0, allowance == 0, totalLimit == 0 else {
                throw SailError("本机视觉不使用外部账户、密钥或计费设置。")
            }
        }
        if !controlledTransport && key.trimmed.isEmpty && !Self.loopback(url.host ?? "") { throw SailError("请先为这个地址保存 API 密钥。") }
        guard url.scheme == "https" || key.isEmpty else { throw SailError("HTTP 本机服务只支持免密钥连接。") }
        guard key.utf8.count <= 4096, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw SailError("请检查 API 密钥，不能含空白或控制字符。")
        }
        guard !model.trimmed.isEmpty, model.count <= 130, !model.contains(where: \.isNewline), notes.count <= 2000,
            (512...4096).contains(outputLimit), (768...2560).contains(maxSide), (1...2000).contains(dailyLimit),
            [inputRate, outputRate, allowance, totalLimit].allSatisfy({ $0.isFinite && (0...1_000_000).contains($0) })
        else {
            throw SailError("请检查模型名、说明长度和用量参数。")
        }
        if account == nil && (allowance > 0 || totalLimit > 0) && (inputRate == 0 || outputRate == 0) {
            throw SailError("设置费用上限时，需要先填写每百万输入和输出 token 的单价。")
        }
    }
}

public struct ModelUsage: Codable, Equatable, Sendable {
    public var input: Int
    public var output: Int
    public var cached: Int
    // Optional for persisted usage records from before cache writes were
    // reported. Reads, ordinary input and the two write classes are disjoint.
    private var written: Int?
    private var longWritten: Int?
    public var cacheWrites: Int { min(max(0,input - cached),max(0,written ?? 0)) }
    public var extendedWrites: Int { min(cacheWrites,max(0,longWritten ?? 0)) }
    public init(input: Int, output: Int, cached: Int = 0, cacheWrites:Int = 0, extendedWrites:Int = 0) {
        self.input = min(100_000_000, max(0, input))
        self.output = min(100_000_000, max(0, output))
        self.cached = min(self.input, max(0, cached))
        if cacheWrites > 0 { written = min(self.input - self.cached,cacheWrites) }
        if extendedWrites > 0 { longWritten = min(written ?? 0,extendedWrites) }
    }
    public func cost(at settings: ModelSettings) -> Double {
        guard settings.account == nil else { return 0 }
        let discounted = settings.tuning.cachedRate
        let price = discounted > 0 ? min(settings.inputRate, discounted) : settings.inputRate
        // The provider's write rates replace the ordinary input rate.
        // Custom endpoints retain the user's own pricing.
        let writes = cacheWrites > 0 && settings.officialAPI ? cacheWrites : 0
        let long = min(writes,extendedWrites)
        let billable = Double(input - cached - writes) + Double(writes - long) * 1.25 + Double(long) * 2.5
        return
            (billable * settings.inputRate + Double(cached) * price + Double(output) * settings.outputRate)
            / 1_000_000
    }
}

/// Writes only aggregate counters. A reservation survives a crash or network interruption.
/// A completed request with usage replaces its estimate. Failed HTTP requests are still counted.
@MainActor public final class UsageLog: ObservableObject {
    public struct Stats: Codable, Equatable, Sendable {
        public var calls = 0
        public private(set) var voiceSeconds: Int?
        public private(set) var reservedLiveSeconds: Int?
        public var liveSeconds: Int { reservedLiveSeconds ?? 0 }
        mutating func reserveCall(_ seconds: Int) { reservedLiveSeconds = liveSeconds + seconds }
        public var onlineSeconds: Int { voiceSeconds ?? 0 }
        mutating func addSeconds(_ value: Int) { voiceSeconds = onlineSeconds + value }
        private var reused: Int?
        public var cachedTokens: Int { reused ?? 0 }
        private var written: Int?
        public var cacheWriteTokens: Int { written ?? 0 }
        public var input = 0
        public var output = 0
        public var unconfirmed = 0
        public var amount = 0.0
        public init() {}
        mutating func reserve(_ estimate: Double) {
            amount += estimate
            calls += 1
            unconfirmed += 1
        }
        mutating func settle(_ estimate: Double, _ final: Double, _ usage: ModelUsage) {
            amount = max(0, amount - estimate) + final
            input += usage.input
            reused = cachedTokens + usage.cached
            written = cacheWriteTokens + usage.cacheWrites
            output += usage.output
            unconfirmed = max(0, unconfirmed - 1)
        }
    }
    struct Book: Codable {
        var day: String
        var today = Stats()
        var total = Stats()
    }
    private let store: UserDefaults?
    private let storeKey = "VoxSail.usage.v1"
    @Published private var book: Book
    private struct Entry {
        var day: String
        var estimate: Double
        var rates: ModelSettings
    }
    private var outstanding = [UUID: Entry]()
    public var today: Stats { book.today }
    public var total: Stats { book.total }
    public init(store: UserDefaults? = nil, now: Date = Date()) {
        self.store = store
        if let data = store?.data(forKey: storeKey), let book = try? JSONDecoder().decode(Book.self, from: data) {
            self.book = book
        } else {
            self.book = Book(day: Self.day(now))
        }
        refresh(now: now)
    }
    private static func day(_ date: Date) -> String {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
    }
    private func persist() {
        if let store, let data = try? JSONEncoder().encode(book) { store.set(data, forKey: storeKey) }
    }
    public func refresh(now: Date = Date()) {
        let key = Self.day(now)
        if key != book.day {
            book.day = key
            book.today = Stats()
            persist()
        }
    }
    public func recordLive(seconds:Int) {
        guard seconds > 0 else { return }
        refresh()
        book.today.reserveCall(seconds)
        book.total.reserveCall(seconds)
        persist()
    }
    public func live(_ seconds: Int, limitMinutes: Int, now: Date = Date()) throws {
        refresh(now: now)
        guard (1...90).contains(limitMinutes), [30, 60, 120, 180, 300].contains(seconds),
            today.liveSeconds + seconds <= limitMinutes * 60
        else {
            throw SailError("今日剩余的实时看屏时长不足。请缩短通话时间。")
        }
        book.today.reserveCall(seconds)
        book.total.reserveCall(seconds)
        persist()
    }
    public func audio(_ seconds: Int, limitMinutes: Int, now: Date = Date()) throws {
        refresh(now: now)
        guard (1...480).contains(limitMinutes), (1...60).contains(seconds),
            today.onlineSeconds + seconds <= limitMinutes * 60
        else { throw SailError("今日在线转写时长已用完，麦克风已关闭。") }
        book.today.addSeconds(seconds)
        book.total.addSeconds(seconds)
        persist()
    }
    public func reserve(estimate: ModelUsage, settings: ModelSettings, now: Date = Date()) throws -> UUID {
        refresh(now: now)
        let predicted = estimate.cost(at: settings)
        guard predicted.isFinite, predicted >= 0, settings.privateSession || settings.dailyLimit > today.calls else {
            throw SailError("今天的模型请求次数已用完。")
        }
        guard settings.account != nil || settings.allowance <= 0 || today.amount + predicted <= settings.allowance
        else {
            throw SailError("这次请求的费用预留会超过今日预算，已停止。")
        }
        guard settings.account != nil || settings.totalLimit <= 0 || total.amount + predicted <= settings.totalLimit
        else {
            throw SailError("这次请求的费用预留会超过累计预算，已停止。")
        }
        let id = UUID()
        book.today.reserve(predicted)
        book.total.reserve(predicted)
        outstanding[id] = Entry(day: book.day, estimate: predicted, rates: settings)
        persist()
        return id
    }
    public func finish(_ id: UUID, usage: ModelUsage?) {
        guard let entry = outstanding.removeValue(forKey: id), let usage else { return }
        let actual = usage.cost(at: entry.rates)
        book.total.settle(entry.estimate, actual, usage)
        if entry.day == book.day { book.today.settle(entry.estimate, actual, usage) }
        persist()
    }
}
