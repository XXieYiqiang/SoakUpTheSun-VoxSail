import Foundation
import MacBridge
import SailCore

@MainActor final class Connections: ObservableObject {
    private let secrets = Secrets()
    private var cached: ModelPlanner?
    private let preview: Bool
    let meter: UsageLog
    let accounts: Accounts
    @Published var checking = false
    @Published var feedback = ""
    @Published var problem = false
    private var probe: Task<Void, Never>?
    init(preview: Bool) {
        self.preview = preview
        self.meter = UsageLog(store: preview ? nil : .standard)
        self.accounts = Accounts(preview: preview)
    }

    // An explicit opt-in for both models. Never reuse an older, single-purpose key.

    func clear() {
        cached?.disconnect()
        cached = nil
        probe?.cancel()
        probe = nil
        checking = false
    }
    func report(_ message: String, error: Bool = false) {
        feedback = message
        problem = error
    }

    func planner(_ options: ModelSettings) async throws -> ModelPlanner {
        guard !preview, options.isOperatorAPI, options.enabled else { throw SailError("请先在「模型与用量」保存 API 密钥。") }
        if let cached, cached.settings == options { return cached }
        let value = try await loadKey(options.plannerScope())
        try Task.checkCancellation()
        let planner = try ModelPlanner(settings: options, key: value, meter: meter)
        cached = planner
        return planner
    }
    func test(_ options: ModelSettings, key input: String) {
        guard !preview, !checking, options.isOperatorAPI else { return }
        checking = true
        report("正在检查规划 API…")
        probe = Task {
            do {
                var key = input.trimmed
                if key.isEmpty { key = try await loadKey(options.plannerScope()) }
                let candidate = try ModelPlanner(settings: options, key: key, meter: meter)
                defer { candidate.disconnect() }
                try await candidate.testConnection()
                try Task.checkCancellation()
                report("规划 API 测试通过。实时对话将在开始时连接。")
            } catch {
                guard !Task.isCancelled else { return }
                report(error.localizedDescription, error: true)
            }
            checking = false
        }
    }
    func voiceOption(service: VoiceService, minutes: Int) -> CloudVoice? {
        guard !preview else { return nil }
        return CloudVoice(
            service: service,
            credential: { [secrets] in
                try await secrets.get(service.endpoint.absoluteString)
            },
            debit: { [meter] seconds in
                try meter.audio(seconds, limitMinutes: minutes)
            })
    }
    func saveVoice(_ input: String, service: VoiceService) async throws {
        guard !preview else { throw SailError("不可在预览中保存。") }
        let account = service.endpoint.absoluteString
        if input.trimmed.isEmpty {
            try SailCore.SpeechChannel.validateKey(await secrets.get(account))
        } else {
            try SailCore.SpeechChannel.validateKey(input.trimmed)
            try await secrets.set(input.trimmed, for: account)
        }
    }
    func eraseVoice(_ service: VoiceService) async throws {
        guard !preview else { return }
        try await secrets.remove(service.endpoint.absoluteString)
    }
    func saveAPIs(_ live: LiveAPI, planner: ModelSettings, liveKey: String, planKey: String) async throws {
        guard !preview else { throw SailError("无法在预览中保存。") }
        let a = try live.scope()
        let b = try planner.plannerScope()
        var first = liveKey.trimmed
        var second = planKey.trimmed
        if first.isEmpty { first = try await loadKey(a) }
        if a == b { second = first } else if second.isEmpty { second = try await loadKey(b) }
        try SailCore.SpeechChannel.validateKey(first)
        try planner.validate(key: second)
        if !liveKey.trimmed.isEmpty { try await secrets.set(first, for: a) }
        if a != b && !planKey.trimmed.isEmpty { try await secrets.set(second, for: b) }
        clear()
    }
    func removeKeys(_ live: LiveAPI, planner: ModelSettings) async throws {
        guard !preview else { return }
        clear()
        for scope in try Set([live.scope(), planner.plannerScope()]) {
            try await secrets.remove(scope)
        }
    }
    func loadKey(_ scope: String) async throws -> String {
        guard !preview else { throw SailError("预览模式不能连接媒体服务。") }
        let value = try await secrets.get(scope)
        guard !value.isEmpty else { throw SailError("请在「模型与用量」为所选接口填写密钥。") }
        return value
    }
    func cancelTest() {
        clear()
        report("已中止测试。")
    }
}
