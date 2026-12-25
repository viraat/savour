import AVFoundation
import FoundationModels
import Speech
import SwiftUI

struct VoiceFoodResult: Equatable {
    let transcript: String
    let items: [SpokenFood]
    /// Words treated as not being food, shown so nothing disappears silently.
    var leftOut: [String] = []
}

enum FoodVoiceError: LocalizedError {
    case microphoneDenied, unsupportedLanguage, microphoneUnavailable

    var errorDescription: String? {
        switch self {
        case .microphoneDenied: return "Allow microphone access in Settings to add food by voice."
        case .unsupportedLanguage: return "Voice input isn’t available in your language."
        case .microphoneUnavailable: return "The microphone isn’t available right now."
        }
    }
}

@MainActor
protocol FoodDictation: AnyObject {
    /// Returns once the microphone is live. `onTranscript` receives the whole text so far.
    func start(hints: [String], onDownload: @escaping () -> Void,
               onTranscript: @escaping (String) -> Void, onInterruption: @escaping () -> Void) async throws
    /// Throws only when recognition failed before anything was heard.
    func finish() async throws -> String
    func cancel()
}

/// Listens, transcribes on the device, then turns the words into food items.
@MainActor
final class FoodVoiceInput: ObservableObject {
    enum Phase { case idle, starting, downloading, listening, matching }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var transcript = ""
    @Published private(set) var result: VoiceFoodResult?
    @Published private(set) var message: String?
    @Published private(set) var needsSettings = false

    var isBusy: Bool { phase != .idle }

    private static let maximumHints = 500
    private static let pauseBeforeFinishing: Duration = .seconds(2.5)
    private static let patienceForFirstWord: Duration = .seconds(8)

    private var dictation: FoodDictation?
    private var matcher = FoodSpeechMatcher(knownFoods: [])
    private var work: Task<Void, Never>?
    private var pauseTimer: Task<Void, Never>?
    private var onResult: ((VoiceFoodResult) -> Void)?

    /// Older systems have no on-device engine that accepts the journal's foods.
    static var isSupported: Bool {
#if DEBUG
        if SimulatedFoodDictation.isRequested { return true }
#endif
        if #available(iOS 26.0, *) { return true }
        return false
    }

    /// `knownFoods` is ordered by relevance to the current entry.
    func start(knownFoods: [String], onResult: @escaping (VoiceFoodResult) -> Void) {
        guard phase == .idle, let dictation = Self.makeDictation() else { return }
        self.dictation = dictation
        self.onResult = onResult
        matcher = FoodSpeechMatcher(knownFoods: knownFoods)
        transcript = ""
        clearFeedback()
        phase = .starting
        work = Task { [weak self] in
            do {
                try await dictation.start(
                    hints: Array(knownFoods.prefix(Self.maximumHints)),
                    onDownload: { self?.phase = .downloading },
                    onTranscript: { self?.heard($0) },
                    onInterruption: { self?.finish() })
                guard let self, !Task.isCancelled else { return dictation.cancel() }
                self.phase = .listening
                self.finishAfter(Self.patienceForFirstWord)
                if #available(iOS 26.0, *) { FoodSpeechModel.prewarm() }
            } catch {
                dictation.cancel()
                guard let self, !Task.isCancelled else { return }
                self.fail(error)
            }
        }
    }

    /// Stops listening and matches what was said.
    func finish() {
        guard phase == .listening, let dictation else { return }
        phase = .matching
        pauseTimer?.cancel()
        work = Task { [weak self, matcher] in
            do {
                let text = try await dictation.finish()
                guard !Task.isCancelled else { return }
                let result = await Self.interpret(text, with: matcher)
                guard let self, !Task.isCancelled else { return }
                self.complete(with: result)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.fail(error)
            }
        }
    }

    /// Uses the words heard so far without waiting for anything, for when the app
    /// is about to lock or close, or the user doesn't want to wait.
    func finishImmediately() {
        guard phase == .listening || phase == .matching else { return }
        let text = transcript
        stop()
        guard !text.isEmpty else { return }
        complete(with: VoiceFoodResult(transcript: text, items: matcher.items(in: text)))
    }

    func cancel() {
        stop()
        clearFeedback()
    }

    func clearFeedback() {
        result = nil
        message = nil
        needsSettings = false
    }

    private func stop() {
        work?.cancel()
        pauseTimer?.cancel()
        dictation?.cancel()
        dictation = nil
        phase = .idle
    }

    private func heard(_ text: String) {
        guard phase == .listening || phase == .matching else { return }
        transcript = text
        if phase == .listening, !text.isEmpty { finishAfter(Self.pauseBeforeFinishing) }
    }

    private func finishAfter(_ delay: Duration) {
        pauseTimer?.cancel()
        pauseTimer = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.finish()
        }
    }

    private func complete(with result: VoiceFoodResult) {
        dictation = nil
        phase = .idle
        guard !result.items.isEmpty else {
            message = result.transcript.isEmpty ? "Nothing was heard. Try again."
                : "No food found in “\(result.transcript)”."
            return
        }
        self.result = result
        onResult?(result)
    }

    private func fail(_ error: Error) {
        dictation = nil
        phase = .idle
        if let error = error as? FoodVoiceError {
            message = error.errorDescription
            if case .microphoneDenied = error { needsSettings = true }
        } else {
            NSLog("Savour voice input failed: %@ %ld", (error as NSError).domain, (error as NSError).code)
            message = "Voice input didn’t work. Try again."
        }
    }

    /// Known foods are matched in code. The language model is only asked when
    /// something is new or ran together, and its answer is checked before use.
    private static func interpret(_ text: String, with matcher: FoodSpeechMatcher) async -> VoiceFoodResult {
        let matched = VoiceFoodResult(transcript: text, items: matcher.items(in: text))
        guard #available(iOS 26.0, *), matcher.isUncertain(text),
              let proposal = await FoodSpeechModel.foods(in: text, usualFoods: matcher.candidates(for: text, limit: 40)),
              let checked = matcher.checked(proposal, transcript: text) else { return matched }
        return VoiceFoodResult(transcript: text, items: checked.items, leftOut: checked.leftOut)
    }

    private static func makeDictation() -> FoodDictation? {
#if DEBUG
        if SimulatedFoodDictation.isRequested { return SimulatedFoodDictation() }
#endif
        if #available(iOS 26.0, *) { return OnDeviceFoodDictation() }
        return nil
    }
}

// MARK: - Apple Intelligence

@available(iOS 26.0, *)
@Generable
private struct SpokenFoodList {
    @Guide(description: "Each separate food or drink, in the order it was said.")
    var foods: [Item]

    @Generable
    struct Item {
        @Guide(description: "The words for this food, copied exactly from the transcript.")
        var heard: String
        @Guide(description: "The usual food that was meant, copied exactly from the list. Empty if it is a different food.")
        var usualFood: String
    }
}

@available(iOS 26.0, *)
@MainActor
private enum FoodSpeechModel {
    private static let instructions = """
        You split dictated food diary entries into separate foods. Speech recognition often \
        misspells food names, especially Indian dishes, and may join or split words. \
        If a food sounds like one of the usual foods, give that usual food. \
        If it is a different food, leave the usual food empty, even when the two are similar dishes. \
        Keep a dish together as one food. Skip words that are not food. Never add a food that was not said.
        """
    private static let timeout: Duration = .seconds(6)
    private static var warmSession: LanguageModelSession?

    private static var isAvailable: Bool {
#if DEBUG
        if SimulatedFoodDictation.isRequested { return false }
#endif
        return SystemLanguageModel.default.isAvailable && SystemLanguageModel.default.supportsLocale()
    }

    static func prewarm() {
        guard isAvailable else { return }
        warmSession = LanguageModelSession(instructions: instructions)
        warmSession?.prewarm()
    }

    /// Returns nil when the model is unavailable, too slow or fails.
    static func foods(in transcript: String, usualFoods: [String]) async -> [(heard: String, knownFood: String)]? {
        guard isAvailable else { return nil }
        let session = warmSession ?? LanguageModelSession(instructions: instructions)
        warmSession = nil
        let request = Task {
            try await session.respond(
                to: "Usual foods:\n\(usualFoods.joined(separator: "\n"))\n\nTranscript: \(transcript)",
                generating: SpokenFoodList.self,
                options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 600)
            ).content.foods
        }
        let deadline = Task {
            try? await Task.sleep(for: timeout)
            request.cancel()
        }
        defer { deadline.cancel() }
        let foods = await withTaskCancellationHandler { try? await request.value } onCancel: { request.cancel() }
        return foods?.map { ($0.heard, $0.usualFood) }
    }
}

// MARK: - Speech recognition

/// `DictationTranscriber` rather than `SpeechTranscriber`, which ignores
/// contextual strings and so can't learn names such as "gunta ponganalu".
@available(iOS 26.0, *)
@MainActor
private final class OnDeviceFoodDictation: FoodDictation {
    private let audioEngine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var results: Task<Void, Error>?
    private var observers: [NSObjectProtocol] = []
    private var isRecording = false
    private var finalText = ""
    private var pendingText = ""

    private var text: String { (finalText + pendingText).trimmingCharacters(in: .whitespacesAndNewlines) }

    func start(hints: [String], onDownload: @escaping () -> Void,
               onTranscript: @escaping (String) -> Void, onInterruption: @escaping () -> Void) async throws {
        guard await AVAudioApplication.requestRecordPermission() else { throw FoodVoiceError.microphoneDenied }
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: .current) else {
            throw FoodVoiceError.unsupportedLanguage
        }
        let transcriber = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
        if let download = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try Task.checkCancellation()
            onDownload()
            try await download.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw FoodVoiceError.unsupportedLanguage
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer
        let context = AnalysisContext()
        context.contextualStrings[.general] = hints
        try await analyzer.setContext(context)
        try await analyzer.prepareToAnalyze(in: format)

        results = Task { [weak self] in
            for try await result in transcriber.results {
                guard let self else { return }
                let words = String(result.text.characters)
                if result.isFinal {
                    self.finalText += words
                    self.pendingText = ""
                } else {
                    self.pendingText = words
                }
                onTranscript(self.text)
            }
        }
        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        input = continuation
        try await analyzer.start(inputSequence: stream)
        try Task.checkCancellation()
        try startRecording(format: format, into: continuation)
        observeInterruptions(onInterruption)
    }

    func finish() async throws -> String {
        stopRecording()
        input?.finish()
        do { try await analyzer?.finalizeAndFinishThroughEndOfInput() }
        catch { await analyzer?.cancelAndFinishNow() }
        analyzer = nil
        do { try await results?.value }
        catch { if text.isEmpty { throw error } }
        return text
    }

    func cancel() {
        stopRecording()
        input?.finish()
        results?.cancel()
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        analyzer = nil
    }

    private func startRecording(format: AVAudioFormat, into input: AsyncStream<AnalyzerInput>.Continuation) throws {
        isRecording = true
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement)
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        let microphone = audioEngine.inputNode
        let microphoneFormat = microphone.outputFormat(forBus: 0)
        guard microphoneFormat.sampleRate > 0, microphoneFormat.channelCount > 0,
              let converter = SpeechAudioConverter(from: microphoneFormat, to: format) else {
            throw FoodVoiceError.microphoneUnavailable
        }
        Self.installTap(on: microphone, format: microphoneFormat, converter: converter, input: input)
        audioEngine.prepare()
        try audioEngine.start()
    }

    /// Outside the main actor because the tap runs on an audio thread.
    private nonisolated static func installTap(on node: AVAudioInputNode, format: AVAudioFormat,
                                               converter: SpeechAudioConverter,
                                               input: AsyncStream<AnalyzerInput>.Continuation) {
        node.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            if let converted = converter.convert(buffer) { input.yield(AnalyzerInput(buffer: converted)) }
        }
    }

    private func stopRecording() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard isRecording else { return }
        isRecording = false
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// A call, or a change of microphone that stops the engine, ends listening
    /// with the words heard so far.
    private func observeInterruptions(_ onInterruption: @escaping () -> Void) {
        let engine = audioEngine
        observers = [
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
            ) { notification in
                let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                guard type == AVAudioSession.InterruptionType.began.rawValue else { return }
                MainActor.assumeIsolated { onInterruption() }
            },
            NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { _ in
                MainActor.assumeIsolated { if !engine.isRunning { onInterruption() } }
            }
        ]
    }
}

/// Resamples microphone audio for the transcriber. Used only from the tap's thread.
final class SpeechAudioConverter: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let format: AVAudioFormat

    init?(from source: AVAudioFormat, to format: AVAudioFormat) {
        guard let converter = AVAudioConverter(from: source, to: format) else { return nil }
        converter.primeMethod = .none
        self.converter = converter
        self.format = format
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var isConsumed = false
        let status = converter.convert(to: output, error: nil) { _, inputStatus in
            inputStatus.pointee = isConsumed ? .noDataNow : .haveData
            defer { isConsumed = true }
            return isConsumed ? nil : buffer
        }
        return status == .error || output.frameLength == 0 ? nil : output
    }
}

#if DEBUG
/// `--simulate-voice "words"` stands in for the microphone in UI tests, and
/// `--simulate-voice-denied` for a refused permission.
@MainActor
private final class SimulatedFoodDictation: FoodDictation {
    nonisolated static var isRequested: Bool { words != nil || isDenied }
    private nonisolated static var isDenied: Bool {
        ProcessInfo.processInfo.arguments.contains("--simulate-voice-denied")
    }
    private nonisolated static var words: String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--simulate-voice"), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    private var speaking: Task<Void, Never>?

    func start(hints: [String], onDownload: @escaping () -> Void,
               onTranscript: @escaping (String) -> Void, onInterruption: @escaping () -> Void) async throws {
        if Self.isDenied { throw FoodVoiceError.microphoneDenied }
        speaking = Task {
            try? await Task.sleep(for: .seconds(0.5))
            if !Task.isCancelled { onTranscript(Self.words ?? "") }
        }
    }

    func finish() async throws -> String { Self.words ?? "" }
    func cancel() { speaking?.cancel() }
}
#endif
