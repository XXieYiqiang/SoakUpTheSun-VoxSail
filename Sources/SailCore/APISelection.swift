import Foundation

public enum CloudEndpoint {
    public static func validate(_ url: URL) throws {
        guard url.scheme == "https", let host = url.host?.lowercased(),
            host.contains("."), !host.contains(".."), !host.hasPrefix("."), !host.hasSuffix("."),
            !host.hasSuffix(".local"), !host.hasSuffix(".localhost"),
            host.split(separator: ".").last?.contains(where: { $0.isLetter }) == true,
            !host.contains(":"), !ModelSettings.loopback(host),
            url.user == nil, url.password == nil, url.fragment == nil, url.query == nil
        else { throw SailError("请使用服务商的 HTTPS 域名，不支持本机地址或带参数的地址。") }
    }
    public static let shared = "net.voxsail.api.live-and-responses.v1"
}

public struct LiveAPI: Codable, Equatable, Sendable {
    public enum Wire: String, Codable, Sendable { case live, omni }
    public var wire: Wire
    public var address: String
    public var model: String
    // Missing in 0.6.0 preferences. Never send a new backend configuration to a third-party gateway.
    public var useLuna: Bool?
    public var planningPercent: Int?
    public var effectivePlanningPercent: Int { min(100,max(50,planningPercent ?? 70)) }
    public var supportsLuna: Bool { wire == .live && (try? endpoint()) == LiveSession.endpoint }
    public var usesLuna: Bool { supportsLuna && useLuna != false }
    public init(
        wire: Wire = .live, address: String = LiveSession.endpoint.absoluteString, model: String = LiveSession.model
    ) {
        self.wire = wire
        self.address = address
        self.model = model
    }
    public func endpoint() throws -> URL {
        guard !model.isEmpty, model.utf8.count <= 130, model.utf8.allSatisfy({ (33...126).contains($0) }),
            address.count <= 380, !address.contains(where: { $0.isWhitespace || $0 == "\\" || $0 == "%" }),
            let url = URL(string: address),
            !url.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
            url.port.map({ (1...65535).contains($0) }) ?? true
        else { throw SailError("请检查实时 API 地址和模型名。") }
        try CloudEndpoint.validate(url)
        return url
    }
    public func scope() throws -> String {
        let url = try endpoint()
        return wire == .live && url == LiveSession.endpoint
            ? CloudEndpoint.shared : "live.v1." + wire.rawValue + "." + url.absoluteString
    }
}

extension ModelSettings {
    public func plannerScope() throws -> String {
        guard account == nil, !controlledTransport, streaming else { throw SailError("请选择在线流式规划 API。") }
        let url = try endpoint()
        try CloudEndpoint.validate(url)
        return officialAPI ? CloudEndpoint.shared : "planner.v1." + url.absoluteString
    }
}
