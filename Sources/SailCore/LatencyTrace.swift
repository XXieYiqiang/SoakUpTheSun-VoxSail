import Foundation

/// Only these fixed categories and numbers can enter the diagnostic channel.
/// Keep this separate from transcripts, screenshots, model payloads and errors.
public enum LatencyStage: String, Codable, Sendable, CaseIterable {
    case callLink, callRecovery, deviceRecovery, callEnd
    case callPreparation, callPermissions, callCredentials, microphoneStart
    case liveOffer, liveAnswer, mediaPath, rtcRoute, rtcHandshake, rtcEvents, rtcSession
    case speechSpan, speechRollback, speechGap, speechRecovered, speechVerdictIgnored
    case socketCreated, socketJoined, socketReused, handshakeWait, writeToEvent
    case metricVisualReady, metricReranked, metricRetained, metricStale, metricReplaced
    case metricIncomplete, metricAmbiguous, metricPrecision, metricParallel, metricRefresh, metricRecheck, metricRegion, metricUnit, metricClipped
    case turnStart, onsetToText, captureQueue, mediaQueue, audioBridge
    case decision, decisionQueue, handoff, earlyHandoff, routing, turnLinked
    case speechJoined, speechRenewed, lateSpeech, forecastLead, forecastReady, forecastJoined, forecastDeclined
    case speechHold, speechResumed, speechPause, openingKept, revisionViewChanged, annotationPlaced
    case revisionRecaptured, revisionTargetKept, textToHandoff, onsetToAction
    case handoffToPlan, handoffToCheck, handoffToAction, userWait, turnEnd
    case requestQueue, requestBuild, socketRotation, requestStart, firstResponse, firstStep, requestEnd, fallback, retry, backup
    case packetBuild, socketOpen, socketRTT, socketWrite, httpReused, requestDNS, requestConnect, requestTLS, requestUpload, requestWait
    case reportedServer, firstEvent, firstGenerated, eventToContent, contentToStep, noContent
    case backupArmed, backupSkipped, backupWon, revisionBatch, focusReused, entryRetained, goalReduced
    case scopePrevented, evidenceRead, evidenceKept, targetRebound, methodExhausted
    case submissionCheck, submissionReview
    case localSpeechHint, framePreparation, framePreparedHit, labelReuse
    case inputVerified, resultChecked, scrollProgress, annotationMounted
    case scrollReceiver, scrollOffset, scrollContent, scrollRecheck, waitingForEvent, waitingForStep
    case firstVisibleEffect, dispatchReceipt, scrollRetarget, scrollAdjusted, planJoined, tailProtected
    case run, planning, observation, preflight, dispatch, settling, replayBlocked

    public var belongsToCall: Bool {
        switch self {
        case .callLink, .callRecovery, .deviceRecovery, .callEnd, .callPreparation, .microphoneStart: true
        case .callPermissions, .callCredentials: true
        case .liveOffer, .liveAnswer, .mediaPath, .rtcRoute, .rtcHandshake, .rtcEvents, .rtcSession: true
        default: false
        }
    }
}

public enum LatencyOutcome: String, Codable, Sendable {
    case ok, started, cancelled, failed, timeout, blocked, unchanged, paused, skipped, superseded
    case network, rejected, invalid, ignored, repeated, uncertain, unrecognized, socketLimit
    case notRouted, incompleteSpeech, noSpeechDecision
    case missingApp, missingWindow, covered, outside, unverified
    case backupOff, budgetLimit, busy, recovering, provisional, verifiedControl, inProgress, unsent
    case paneChanged, paneBoundary, pageChanged, opposite, manualInput, inputUnavailable

    public var needsAttention: Bool {
        switch self {
        case .failed, .timeout, .blocked, .unchanged, .network, .rejected, .socketLimit, .invalid, .repeated,
             .uncertain, .unrecognized, .notRouted, .incompleteSpeech, .noSpeechDecision,
             .missingApp, .missingWindow, .covered, .outside, .unverified, .paneChanged, .pageChanged, .opposite,
             .manualInput, .inputUnavailable: return true
        default: return false
        }
    }
}

public enum LatencyKind: String, Codable, Sendable {
    case direct, assisted, native, webKit, http, socket, visual, text
    case click, type, key, scroll, launch, drag, pointer, annotation, observe, wait, other
    case clarification, approval, guidance
}

public enum LatencyRetention: Int, Sendable, Codable, CaseIterable {
    case disabled = -1, session = 0, threeDays = 3
    public var savesToDisk: Bool { rawValue > 0 }
    func accepts(_ time: Date, at date: Date) -> Bool {
        self != .disabled && (!savesToDisk || time >= date.addingTimeInterval(-86400 * Double(rawValue)))
    }
}

public struct SpeechSpan: Codable, Sendable, Equatable {
    public let source, draft, admitted: Int
    public let eventRevision: Int?
    package init(source:Int, draft:Int, admitted:Int, eventRevision:Int?) {
        self.source = source
        self.draft = draft
        self.admitted = admitted
        self.eventRevision = eventRevision
    }
}

public struct LatencySample: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let time: Date
    public let stage: LatencyStage
    public let outcome: LatencyOutcome
    public let milliseconds: Int?
    public let task: UUID?
    public let turn: UUID?
    public let request: UUID?
    public let step: Int?
    public let kind: LatencyKind?
    public let status: Int?
    public internal(set) var connection: UUID? = nil
    public internal(set) var span: SpeechSpan? = nil
    public internal(set) var speechRevision: Int? = nil
    public internal(set) var evidenceCount: Int? = nil

    init(_ stage: LatencyStage, _ milliseconds: Int? = nil, outcome: LatencyOutcome = .ok,
         task: UUID? = nil, turn: UUID? = nil, request: UUID? = nil, step: Int? = nil,
         kind: LatencyKind? = nil, status: Int? = nil, at time: Date = Date()) {
        self.id = UUID()
        self.time = Date(timeIntervalSince1970: (time.timeIntervalSince1970 * 1000).rounded(.down) / 1000)
        self.stage = stage
        self.outcome = outcome
        self.milliseconds = milliseconds.flatMap { $0 >= 0 ? $0 : nil }
        self.task = task
        self.turn = turn
        self.request = request
        self.step = step.flatMap { $0 >= 0 ? $0 : nil }
        self.kind = kind
        self.status = status.flatMap { (100...599).contains($0) ? $0 : nil }
    }

    public static func export(_ samples: [Self]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        var data = Data()
        for sample in samples {
            data.append(try encoder.encode(sample))
            data.append(0x0a)
        }
        return data
    }
}

/// Each row is one interval. Nested and concurrent intervals must not be summed.
public struct LatencySummary: Identifiable, Sendable {
    public let id: LatencyStage
    public let median: Int
    public let p95: Int
    public let count: Int

    public static func recent(_ samples: [LatencySample]) -> [Self] {
        let stages: [LatencyStage] = [
            .callLink, .onsetToText, .textToHandoff, .decision, .handoffToAction, .onsetToAction, .firstVisibleEffect,
            .packetBuild, .requestQueue, .requestBuild, .socketOpen, .handshakeWait, .writeToEvent, .socketRTT, .socketWrite, .requestWait,
            .firstEvent, .eventToContent, .contentToStep, .firstStep,
            .preflight, .dispatch, .settling
        ]
        var buckets = [LatencyStage:[Int]]()
        for row in samples.suffix(1000) where row.outcome == .ok {
            if let ms = row.milliseconds { buckets[row.stage, default: []].append(ms) }
        }
        return stages.compactMap { key in
            guard let values = buckets[key]?.sorted(), !values.isEmpty else { return nil }
            let count = values.count
            let lower = values[(count - 1) / 2]
            let median = lower + (values[count / 2] - lower) / 2
            return Self(id: key, median: median, p95: values[(count * 95 - 1) / 100], count: count)
        }
    }
}

extension LatencySample {
    /// A speech segment can finish before its task becomes known. Only an
    /// explicit correlation can attach earlier rows to the later task.
    public static func forTask(_ task: UUID, in rows: [Self]) -> [Self] {
        var turns = Set<UUID>(), requests = Set<UUID>()
        for row in rows where row.task == task {
            if let id = row.turn { turns.insert(id) }
            if let id = row.request { requests.insert(id) }
        }
        func belongs(_ row: Self) -> Bool {
            if let owner = row.task { return owner == task }
            return row.turn.map(turns.contains) == true || row.request.map(requests.contains) == true
        }
        // Prewarm may predate the task. Link only the shared connection's
        // creation and handshake, never another request's activity.
        let sockets = Set(rows.lazy.filter(belongs).compactMap(\.connection))
        return rows.filter { row in
            if belongs(row) { return true }
            guard row.task == nil, row.request == nil,
                  row.stage == .socketCreated || row.stage == .socketOpen,
                  let socket = row.connection else { return false }
            return sockets.contains(socket)
        }
    }
}

/// The application attaches one destination for the current process. A preview,
/// the command-line tools and a unit-test Navigator have no default file sink.
@MainActor public enum LatencyTrace {
    private static weak var destination: LatencyArchive?

    public static func connect(_ archive: LatencyArchive?) { destination = archive }

    public static func record(_ stage: LatencyStage, _ milliseconds: Int? = nil,
                              outcome: LatencyOutcome = .ok, task: UUID? = nil, turn: UUID? = nil,
                              request: UUID? = nil, step: Int? = nil, kind: LatencyKind? = nil,
                              status: Int? = nil, count: Int? = nil, revision: Int? = nil,
                              connection: UUID? = nil, span: SpeechSpan? = nil) {
        guard let destination, destination.retention != .disabled else { return }
        var row = LatencySample(stage, milliseconds, outcome: outcome, task: task,
                                turn: turn, request: request, step: step, kind: kind, status: status)
        row.connection = connection
        row.span = span
        row.speechRevision = revision
        row.evidenceCount = count.map { max(0,min(9999,$0)) }
        destination.append(row)
    }

    public nonisolated static func ms(since start: ContinuousClock.Instant) -> Int {
        let span = start.duration(to: .now).components
        return max(0, Int(span.seconds * 1000 + span.attoseconds / 1_000_000_000_000_000))
    }
}
