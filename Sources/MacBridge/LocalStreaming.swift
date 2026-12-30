import AVFoundation
import Foundation
import SailCore
import Speech

/// One locally converted 16 kHz stream per utterance. No disk, model downloads,
/// credentials, endpoint, desktop input or account state are involved.
@MainActor protocol LocalTranscription: AnyObject {
    func push(_ pcm: Data) throws
    func finish()
    func cancel()
}

#if compiler(>=6.2)
    @available(macOS 26.0, *)
    @MainActor final class LocalStreaming: LocalTranscription {
        typealias Input = AsyncStream<AnalyzerInput>
        private let primary = Input.makeStream(bufferingPolicy: .bufferingOldest(128))
        private let secondary = Input.makeStream(bufferingPolicy: .bufferingOldest(128))
        private let audio: AVAudioFormat
        private let terminal: SpeechAnalyzer
        private let review: SpeechAnalyzer?
        private let speech: SpeechTranscriber
        private let dictation: DictationTranscriber?
        private var closed = false
        private var stopped = false

        init(policy: ListeningPolicy, style: ListenStyle) async throws {
            let desired = Locale(identifier: policy.language).identifier.replacingOccurrences(of: "-", with: "_")
                .lowercased()
            func matches(_ locale: Locale) -> Bool {
                locale.identifier.replacingOccurrences(of: "-", with: "_").lowercased() == desired
            }
            guard SpeechTranscriber.isAvailable,
                let language = await SpeechTranscriber.installedLocales.first(where: matches),
                let audio = AVAudioFormat(
                    commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)
            else { throw SailError("这台 Mac 上没有可用的本机流式模型。请在「语音与快捷键」选择系统听写或其他已安装语言。") }
            self.audio = audio
            let unit = SpeechTranscriber(locale: language, preset: .progressiveTranscription)
            speech = unit
            terminal = SpeechAnalyzer(modules: [unit])
            guard await unit.availableCompatibleAudioFormats.contains(audio) else {
                throw SailError("已安装的语言模型不支持本机语音格式。")
            }
            if policy.decoder == .paired && style != .dictation {
                guard let locale = await DictationTranscriber.installedLocales.first(where: matches) else {
                    throw SailError("双重核对还需要相同语言的本机听写模型。可在「语音与快捷键」改用单个识别器。")
                }
                let alternate = DictationTranscriber(locale: locale, preset: .shortDictation)
                guard await alternate.availableCompatibleAudioFormats.contains(audio),
                    DictationTranscriber.Preset.shortDictation.reportingOptions.isEmpty
                else { throw SailError("这份系统听写模型无法核对完整语音。") }
                dictation = alternate
                review = SpeechAnalyzer(modules: [alternate])
            } else {
                dictation = nil
                review = nil
            }
            for analyzer in [terminal, review].compactMap({ $0 }) {
                try Task.checkCancellation()
                let context = AnalysisContext()
                context.contextualStrings[.general] = policy.contextualWords
                try await analyzer.setContext(context)
            }
        }

        func push(_ pcm: Data) throws {
            guard !closed, !stopped, pcm.count.isMultiple(of: 2), pcm.count <= 192000 else {
                throw SailError("音频批次无效，本句已取消。")
            }
            guard !pcm.isEmpty else { return }
            let size = AVAudioFrameCount(pcm.count / 2)
            guard let block = AVAudioPCMBuffer(pcmFormat: audio, frameCapacity: size),
                let dst = block.int16ChannelData?[0]
            else {
                throw SailError("无法准备本机识别音频。")
            }
            block.frameLength = size
            _ = pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: dst, count: pcm.count))
            let input = AnalyzerInput(buffer: block)
            guard case .enqueued = primary.continuation.yield(input) else {
                throw SailError("语音帧已中断，没有提交指令。")
            }
            if dictation != nil {
                guard case .enqueued = secondary.continuation.yield(input) else {
                    throw SailError("语音核对不完整，没有提交指令。")
                }
            }
        }
        func finish() {
            guard !closed else { return }
            closed = true
            primary.continuation.finish()
            secondary.continuation.finish()
        }
        func cancel() {
            guard !stopped else { return }
            stopped = true
            finish()
            let a = terminal
            let b = review
            Task {
                await a.cancelAndFinishNow()
                if let b { await b.cancelAndFinishNow() }
            }
        }

        private func consume(_ source: Input, analyzer: SpeechAnalyzer) async throws {
            _ = try await analyzer.analyzeSequence(source)
            try Task.checkCancellation()
            guard closed && !stopped else { throw SailError("本机语音流意外结束，没有提交本句。") }
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        }

        // A call needs only the current segment and its audio time. No
        // ever-growing transcript and no second microphone tap.
        func segments(_ emit:@escaping @MainActor (String,Double,Double,Bool)->Void) async throws {
            let reader = Task {
                for try await result in speech.results {
                    try Task.checkCancellation()
                    let range = result.range
                    emit(String(result.text.characters),range.start.seconds,range.end.seconds,result.isFinal)
                }
            }
            defer { reader.cancel() }
            try await withTaskCancellationHandler(operation: {
                try await consume(primary.stream, analyzer:terminal)
                try await reader.value
            }, onCancel: {
                Task { @MainActor [weak self] in self?.cancel() }
            })
        }

        private func first(_ caption: @escaping @MainActor (String) -> Void) async throws -> String {
            var committed = ""
            for try await result in speech.results {
                try Task.checkCancellation()
                guard !stopped else { throw CancellationError() }
                let text = String(result.text.characters)
                let view = committed + text
                guard view.count <= 12000 else { throw SailError("本句太长，请分段说。") }
                if result.isFinal { committed = view }
                caption(view)
            }
            return committed.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private func second() async throws -> String? {
            guard let dictation else { return nil }
            // This preset requests no volatile updates. Some SDKs set finalization
            // time to zero for a complete short dictation. Never release its result
            // until both analyzer completion and the end of the stream.
            var committed = ""
            for try await result in dictation.results {
                try Task.checkCancellation()
                guard !stopped else { throw CancellationError() }
                committed += String(result.text.characters)
                guard committed.count <= 12000 else { throw SailError("核对语句过长。") }
            }
            return committed.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func listen(caption: @escaping @MainActor (String) -> Void) async throws -> (String, String?) {
            let a = Task { try await first(caption) }
            let b = Task { try await second() }
            let v = Task { try await consume(primary.stream, analyzer: terminal) }
            let w = Task { if let review { try await consume(secondary.stream, analyzer: review) } }
            return try await withTaskCancellationHandler(
                operation: {
                    do {
                        _ = try await v.value
                        _ = try await w.value
                        let transcripts = try await (a.value, b.value)
                        try Task.checkCancellation()
                        guard !stopped, closed else { throw CancellationError() }
                        return transcripts
                    } catch {
                        a.cancel()
                        b.cancel()
                        v.cancel()
                        w.cancel()
                        cancel()
                        throw error
                    }
                },
                onCancel: {
                    Task { @MainActor [weak self] in self?.cancel() }
                })
        }
    }
#endif
