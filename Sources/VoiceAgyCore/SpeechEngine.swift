import AVFoundation
import Foundation

public enum PlaybackState: String, Sendable {
    case idle
    case synthesizing
    case playing
    case paused

    public var displayName: String {
        switch self {
        case .idle: return "就绪"
        case .synthesizing: return "合成中"
        case .playing: return "播报中"
        case .paused: return "已暂停"
        }
    }
}

public struct SystemVoiceInfo: Identifiable, Hashable, Sendable {
    public var id: String { identifier }
    public let identifier: String
    public let name: String
    public let language: String
    public let qualityRank: Int
    public let qualityLabel: String

    public var isChinese: Bool {
        language.lowercased().hasPrefix("zh")
    }

    public var isEnglish: Bool {
        language.lowercased().hasPrefix("en")
    }

    public var displaySubtitle: String {
        if qualityLabel.isEmpty {
            return language
        }
        return "\(language) · \(qualityLabel)"
    }
}

public struct SpeechQueueItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let title: String
    public let source: String?
    public let eventKind: SpeechEventKind
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        text: String,
        title: String = "语音播报",
        source: String? = nil,
        eventKind: SpeechEventKind = .custom,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.text = text
        self.title = title
        self.source = source
        self.eventKind = eventKind
        self.createdAt = createdAt
    }
}

@MainActor
public final class SpeechEngine: NSObject, ObservableObject {
    public static let maxQueueSize = 6

    @Published public private(set) var playbackState: PlaybackState = .idle
    @Published public private(set) var lastSpokenText: String = ""
    @Published public private(set) var recentHistory: [String] = []
    @Published public private(set) var lastError: String = ""
    @Published public private(set) var currentItem: SpeechQueueItem?
    @Published public private(set) var pendingQueue: [SpeechQueueItem] = []

    public var onItemStarted: ((SpeechQueueItem) -> Void)?
    internal var customPlayHandler: ((String, VoiceConfig, UInt64) async -> Void)?

    private let synthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var audioContinuation: CheckedContinuation<Void, Never>?
    private var synthContinuation: CheckedContinuation<Void, Never>?
    private var playbackTask: Task<Void, Never>?
    private var generationID: UInt64 = 0
    private var isPausedByUser = false
    private var activeEngineKind: VoiceEngine?
    private var lastCompletedSource: String?

    public override init() {
        super.init()
        synthesizer.delegate = self
    }

    public static func availableSystemVoices() -> [SystemVoiceInfo] {
        let voices = AVSpeechSynthesisVoice.speechVoices()
        let mapped = voices.map { v -> SystemVoiceInfo in
            let rank: Int
            let label: String
            switch v.quality {
            case .premium:
                rank = 0
                label = "高阶"
            case .enhanced:
                rank = 1
                label = "增强"
            default:
                rank = 2
                label = ""
            }
            return SystemVoiceInfo(
                identifier: v.identifier,
                name: v.name,
                language: v.language,
                qualityRank: rank,
                qualityLabel: label
            )
        }
        return mapped.sorted { a, b in
            let langA = a.isChinese ? 0 : (a.isEnglish ? 1 : 2)
            let langB = b.isChinese ? 0 : (b.isEnglish ? 1 : 2)
            if langA != langB { return langA < langB }
            if a.qualityRank != b.qualityRank { return a.qualityRank < b.qualityRank }
            return a.name < b.name
        }
    }

    public static func resolveSystemVoice(named nameOrID: String) -> AVSpeechSynthesisVoice? {
        let all = AVSpeechSynthesisVoice.speechVoices()
        if let exactID = all.first(where: { $0.identifier == nameOrID }) {
            return exactID
        }
        let matchingByName = all.filter { $0.name.caseInsensitiveCompare(nameOrID) == .orderedSame }
        if !matchingByName.isEmpty {
            return matchingByName.sorted { $0.quality.rawValue > $1.quality.rawValue }.first
        }
        let prefix = nameOrID.split(separator: "(").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? nameOrID
        if !prefix.isEmpty {
            let fuzzy = all.filter { $0.name.localizedCaseInsensitiveContains(prefix) }
            if !fuzzy.isEmpty {
                return fuzzy.sorted { $0.quality.rawValue > $1.quality.rawValue }.first
            }
        }
        return AVSpeechSynthesisVoice(language: "zh-CN")
    }

    public func recordHistory(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastSpokenText = trimmed
        recentHistory.removeAll { $0 == trimmed }
        recentHistory.insert(trimmed, at: 0)
        if recentHistory.count > 5 {
            recentHistory = Array(recentHistory.prefix(5))
        }
    }

    public func enqueue(_ item: SpeechQueueItem, config: VoiceConfig, recordHistory shouldRecord: Bool = true) {
        let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let normalizedItem = SpeechQueueItem(
            id: item.id,
            text: trimmed,
            title: item.title,
            source: item.source,
            eventKind: item.eventKind,
            createdAt: item.createdAt
        )

        if shouldRecord {
            recordHistory(trimmed)
        }

        if config.queueBehavior == .interrupt {
            stop()
            startPlaying(normalizedItem, config: config)
            return
        }

        if playbackState == .idle && currentItem == nil && pendingQueue.isEmpty {
            startPlaying(normalizedItem, config: config)
            return
        }

        if currentItem?.text == trimmed || pendingQueue.last?.text == trimmed {
            return
        }
        if pendingQueue.count >= Self.maxQueueSize {
            pendingQueue.removeFirst()
        }
        pendingQueue.append(normalizedItem)
    }

    public func speak(_ text: String, config: VoiceConfig, recordHistory shouldRecord: Bool = true) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if shouldRecord {
            recordHistory(trimmed)
        }
        stop()
        let item = SpeechQueueItem(text: trimmed, title: "语音播报", source: nil, eventKind: .custom)
        startPlaying(item, config: config)
    }

    public func speakAndWait(_ text: String, config: VoiceConfig) async {
        speak(text, config: config)
        await playbackTask?.value
    }

    public func replay(index: Int = 0, config: VoiceConfig) {
        let target: String
        if recentHistory.indices.contains(index) {
            target = recentHistory[index]
        } else {
            target = lastSpokenText
        }
        guard !target.isEmpty else { return }
        speak(target, config: config, recordHistory: false)
    }

    public func skipCurrent(config: VoiceConfig) {
        cancelActivePlaybackOnly()
        if !pendingQueue.isEmpty {
            let next = pendingQueue.removeFirst()
            startPlaying(next, config: config)
        } else {
            currentItem = nil
            activeEngineKind = nil
            playbackState = .idle
        }
    }

    public func clearQueue() {
        pendingQueue.removeAll()
    }

    public func pause() {
        guard playbackState == .playing else { return }
        isPausedByUser = true
        if activeEngineKind == .edgeTTS || activeEngineKind == .customHTTP {
            audioPlayer?.pause()
            playbackState = .paused
        } else if activeEngineKind == .macOSSay {
            synthesizer.pauseSpeaking(at: .word)
            playbackState = .paused
        }
    }

    public func resume() {
        guard playbackState == .paused else { return }
        isPausedByUser = false
        if activeEngineKind == .edgeTTS || activeEngineKind == .customHTTP {
            audioPlayer?.play()
            playbackState = .playing
        } else if activeEngineKind == .macOSSay {
            synthesizer.continueSpeaking()
            playbackState = .playing
        }
    }

    public func togglePause() {
        if playbackState == .playing {
            pause()
        } else if playbackState == .paused {
            resume()
        }
    }

    public func stop() {
        pendingQueue.removeAll()
        cancelActivePlaybackOnly()
        currentItem = nil
        activeEngineKind = nil
        playbackState = .idle
    }

    private func cancelActivePlaybackOnly() {
        generationID &+= 1
        isPausedByUser = false
        playbackTask?.cancel()
        playbackTask = nil

        if let player = audioPlayer {
            player.stop()
            audioPlayer = nil
        }
        if let cont = audioContinuation {
            audioContinuation = nil
            cont.resume()
        }

        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        if let cont = synthContinuation {
            synthContinuation = nil
            cont.resume()
        }

        activeEngineKind = nil
        playbackState = .idle
    }

    private func startPlaying(_ item: SpeechQueueItem, config: VoiceConfig) {
        generationID &+= 1
        let myGen = generationID
        isPausedByUser = false
        lastError = ""
        currentItem = item

        let spokenText = formattedSpokenText(for: item, config: config)
        onItemStarted?(item)

        if let customPlayHandler {
            playbackState = .playing
            playbackTask = Task { [weak self] in
                guard let self else { return }
                await customPlayHandler(spokenText, config, myGen)
                self.handleItemFinished(item: item, config: config, gen: myGen)
            }
            return
        }

        switch config.engine {
        case .macOSSay:
            playbackState = .playing
            playbackTask = Task { [weak self] in
                guard let self else { return }
                await self.playWithSystemVoice(spokenText, config: config, gen: myGen)
                self.handleItemFinished(item: item, config: config, gen: myGen)
            }
        case .edgeTTS:
            playbackState = .synthesizing
            playbackTask = Task { [weak self] in
                guard let self else { return }
                await self.playWithEdgeTTS(spokenText, config: config, gen: myGen)
                self.handleItemFinished(item: item, config: config, gen: myGen)
            }
        case .customHTTP:
            playbackState = .synthesizing
            playbackTask = Task { [weak self] in
                guard let self else { return }
                await self.playWithCustomHTTPTTS(spokenText, config: config, gen: myGen)
                self.handleItemFinished(item: item, config: config, gen: myGen)
            }
        }
    }

    private func handleItemFinished(item: SpeechQueueItem, config: VoiceConfig, gen: UInt64) {
        guard generationID == gen, !Task.isCancelled else { return }
        if let source = item.source, !source.isEmpty {
            lastCompletedSource = source
        }
        if !pendingQueue.isEmpty {
            let next = pendingQueue.removeFirst()
            startPlaying(next, config: config)
        } else {
            currentItem = nil
            activeEngineKind = nil
            playbackState = .idle
        }
    }

    private func formattedSpokenText(for item: SpeechQueueItem, config: VoiceConfig) -> String {
        guard config.announceSourcePrefix,
              item.eventKind != .test,
              let src = item.source?.trimmingCharacters(in: .whitespacesAndNewlines),
              !src.isEmpty else {
            return item.text
        }
        let sourceChanged = lastCompletedSource != nil && lastCompletedSource != src
        let hasBacklog = !pendingQueue.isEmpty
        guard (sourceChanged || hasBacklog), !item.text.hasPrefix(src) else {
            return item.text
        }
        return "\(src)：\(item.text)"
    }

    private func playWithEdgeTTS(_ text: String, config: VoiceConfig, gen: UInt64) async {
        await playAudioChunks(
            text,
            engineKind: .edgeTTS,
            errorLabel: "Edge-TTS",
            config: config,
            gen: gen,
            applyPlayerVolume: false
        ) { chunk in
            try await EdgeTTS.synthesizeChunk(
                text: chunk,
                voice: config.voice,
                rate: config.rate,
                volume: config.volume,
                pitch: config.pitch,
                proxyMode: config.proxyMode,
                timeout: config.synthTimeout
            )
        }
    }

    private func playWithCustomHTTPTTS(_ text: String, config: VoiceConfig, gen: UInt64) async {
        await playAudioChunks(
            text,
            engineKind: .customHTTP,
            errorLabel: "HTTP TTS",
            config: config,
            gen: gen,
            applyPlayerVolume: true
        ) { chunk in
            try await OpenAICompatibleTTS.synthesizeChunk(
                text: chunk,
                baseURL: config.httpTTSBaseURL,
                model: config.httpTTSModel,
                voice: config.httpTTSVoice,
                responseFormat: config.httpTTSFormat,
                rate: config.rate,
                proxyMode: config.proxyMode,
                timeout: config.synthTimeout
            )
        }
    }

    private func playAudioChunks(
        _ text: String,
        engineKind: VoiceEngine,
        errorLabel: String,
        config: VoiceConfig,
        gen: UInt64,
        applyPlayerVolume: Bool,
        synthesize: @escaping @Sendable (String) async throws -> Data
    ) async {
        let chunks = TextCleaner.splitForPipelining(text)
        guard !chunks.isEmpty else { return }

        let tasks = chunks.map { chunk in
            Task<Data, Error> {
                try await synthesize(chunk)
            }
        }
        defer {
            for task in tasks {
                task.cancel()
            }
        }

        let playerVolume: Float = applyPlayerVolume
            ? min(1.0, max(0.05, Float(1.0 + ProsodyParser.parsePercent(config.volume, fallback: 0.0) / 100.0)))
            : 1.0

        for (index, task) in tasks.enumerated() {
            if Task.isCancelled || generationID != gen { return }
            do {
                let audioData = try await task.value
                if Task.isCancelled || generationID != gen { return }
                guard !audioData.isEmpty else { continue }
                activeEngineKind = engineKind
                playbackState = isPausedByUser ? .paused : .playing
                try await playAudioData(audioData, volume: playerVolume, gen: gen)
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled || generationID != gen { return }
                let msg = error.localizedDescription
                lastError = msg
                VoicePaths.logError("\(errorLabel) 失败: \(msg)")
                if config.fallbackToSay {
                    let remainingText = chunks[index...].joined(separator: " ")
                    await playWithSystemVoice(remainingText, config: config, gen: gen)
                }
                return
            }
        }
    }

    private func playAudioData(_ data: Data, volume: Float = 1.0, gen: UInt64) async throws {
        let player = try AVAudioPlayer(data: data)
        player.delegate = self
        player.volume = volume
        player.prepareToPlay()
        self.audioPlayer = player

        if !isPausedByUser {
            player.play()
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if self.generationID != gen {
                continuation.resume()
                return
            }
            self.audioContinuation = continuation
        }
        if self.audioPlayer === player {
            self.audioPlayer = nil
        }
    }

    private func playWithSystemVoice(_ text: String, config: VoiceConfig, gen: UInt64) async {
        guard !Task.isCancelled, generationID == gen else { return }
        activeEngineKind = .macOSSay
        playbackState = .playing

        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.resolveSystemVoice(named: config.sayVoice)

        let ratePct = ProsodyParser.parsePercent(config.rate, fallback: 15.0)
        let mappedRate = Float(0.5 * (1.0 + ratePct / 100.0))
        utterance.rate = min(0.75, max(0.25, mappedRate))

        let volPct = ProsodyParser.parsePercent(config.volume, fallback: 0.0)
        utterance.volume = min(1.0, max(0.05, Float(1.0 + volPct / 100.0)))

        let pitchHz = ProsodyParser.parseHz(config.pitch, fallback: 0.0)
        utterance.pitchMultiplier = min(1.5, max(0.5, Float(1.0 + pitchHz / 100.0)))

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if self.generationID != gen {
                continuation.resume()
                return
            }
            self.synthContinuation = continuation
            self.synthesizer.speak(utterance)
        }
    }
}

extension SpeechEngine: AVAudioPlayerDelegate {
    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            if self.audioPlayer === player, let cont = self.audioContinuation {
                self.audioContinuation = nil
                cont.resume()
            }
        }
    }

    nonisolated public func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            if let error {
                self.lastError = "音频解码失败: \(error.localizedDescription)"
                VoicePaths.logError(self.lastError)
            }
            if self.audioPlayer === player, let cont = self.audioContinuation {
                self.audioContinuation = nil
                cont.resume()
            }
        }
    }
}

extension SpeechEngine: AVSpeechSynthesizerDelegate {
    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            if let cont = self.synthContinuation {
                self.synthContinuation = nil
                cont.resume()
            }
        }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            if let cont = self.synthContinuation {
                self.synthContinuation = nil
                cont.resume()
            }
        }
    }
}
