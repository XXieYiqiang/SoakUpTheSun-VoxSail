import Foundation
import SailCore

/// A slow system read may outlive the caller even after cancellation. This
/// channel accepts at most one complete set of labels. It never touches the
/// navigator, accesses a window or merges guesses from different passes.
enum FrameRead {
    typealias Source = @Sendable () throws -> [WordBox]
    private enum Event: Sendable {
        case words([WordBox])
        case failed(Error)
        case started
        case unavailable
        case expired
    }

    /// All inputs refer to a single immutable image. A late Vision call
    /// cannot delay returning a successful standby result or a cancellation.
    static func run(
        after delay: Int = 1800, limit: Int = 25_000, primary: @escaping @Sendable () async throws -> [WordBox],
        standby: Source?
    ) async throws -> [WordBox] {
        try Task.checkCancellation()
        let (events, sink) = AsyncStream.makeStream(of: Event.self)
        let initial = Task.detached(priority: .userInitiated) {
            do {
                try Task.checkCancellation()
                let labels = try await primary()
                try Task.checkCancellation()
                sink.yield(.words(labels))
            } catch { sink.yield(.failed(error)) }
        }
        let backup = standby.map { read in
            Task.detached(priority: .userInitiated) {
                do {
                    try await Task.sleep(for: .milliseconds(delay))
                    try Task.checkCancellation()
                    sink.yield(.started)
                    let labels = try read()
                    try Task.checkCancellation()
                    sink.yield(.words(labels))
                } catch { sink.yield(.unavailable) }
            }
        }
        let timeout = Task.detached(priority: .userInitiated) {
            do {
                try await Task.sleep(for: .milliseconds(limit))
                try Task.checkCancellation()
                sink.yield(.expired)
            } catch {}
        }
        defer {
            sink.finish()
            initial.cancel()
            backup?.cancel()
            timeout.cancel()
        }
        var error: Error?
        var waiting = false
        for await event in events {
            try Task.checkCancellation()
            switch event {
            case .words(let labels):
                return labels
            case .failed(let first):
                if !waiting || first is CancellationError { throw first }
                error = first
            case .started: waiting = true
            case .unavailable:
                if let error { throw error }
                waiting = false
            case .expired:
                throw error ?? SailError("本机识别等待过久，已放弃这一次读取。")
            }
        }
        throw CancellationError()
    }
}
