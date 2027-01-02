import AVFoundation
import Foundation
import os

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
    private var streamingPlayer: StreamingAudioPlayer?
    private var synthContinuation: CheckedContinuation<Void, Never>?
    private var playbackTask: Task<Void, Never>?
    private var generationID: UInt64 = 0
    private var isPausedByUser = false
    private var activeEngineKind: VoiceEngine?
    private var lastCompletedSource: String?

    // Cached system voice metadata (populated asynchronously off-MainActor to avoid 46ms XPC stalls).
    nonisolated private static let cachedVoicesLock = OSAllocatedUnfairLock<[AVSpeechSynthesisVoice]>(initialState: [])

    public override init() {
        super.init()
        synthesizer.delegate = self
    }

    nonisolated public static func cacheSystemVoices(_ voices: [AVSpeechSynthesisVoice]) {
        cachedVoicesLock.withLock { $0 = voices }
    }

    nonisolated public static func availableSystemVoices() -> [SystemVoiceInfo] {
        let voices = AVSpeechSynthesisVoice.speechVoices()
        cacheSystemVoices(voices)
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

    /// Resolves a system voice without incurring the 46ms synchronous `speechVoices()` XPC call when cached or given an identifier.
    nonisolated public static func resolveSystemVoice(named nameOrID: String) -> AVSpeechSynthesisVoice? {
        if let directID = AVSpeechSynthesisVoice(identifier: nameOrID) {
            return directID
        }
        var pool = cachedVoicesLock.withLock { $0 }
        if pool.isEmpty {
            pool = AVSpeechSynthesisVoice.speechVoices()
            cacheSystemVoices(pool)
        }
        if let exactID = pool.first(where: { $0.identifier == nameOrID }) {
            return exactID
        }
        let matchingByName = pool.filter { $0.name.caseInsensitiveCompare(nameOrID) == .orderedSame }
        if !matchingByName.isEmpty {
            return matchingByName.sorted { $0.quality.rawValue > $1.quality.rawValue }.first
        }
        let prefix = nameOrID.split(separator: "(").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? nameOrID
        if !prefix.isEmpty {
            let fuzzy = pool.filter { $0.name.localizedCaseInsensitiveContains(prefix) }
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

    public func updateCurrentItemText(_ newText: String) {
        guard let item = currentItem else { return }
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        currentItem = SpeechQueueItem(
            id: item.id,
            text: trimmed,
            title: item.title,
            source: item.source,
            eventKind: item.eventKind,
            createdAt: item.createdAt
        )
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

    /// Streams sentences produced incrementally (e.g. from SSE AI summarizer) straight into a single gapless player.
    public func playStreamingSentences(
        item: SpeechQueueItem,
        events: AsyncStream<SummaryStreamEvent>,
        config: VoiceConfig,
        onCompleted: @escaping @MainActor (SummaryResult) -> Void
    ) {
        if config.queueBehavior == .interrupt {
            stop()
        } else if playbackState != .idle || currentItem != nil || !pendingQueue.isEmpty {
            // Queue fallback: collect final summary and enqueue in order without clobbering active playback.
            Task { @MainActor [weak self] in
                var finalResult: SummaryResult?
                for await ev in events {
                    if case .completed(let res) = ev {
                        finalResult = res
                    }
                }
                guard let self, let res = finalResult else { return }
                onCompleted(res)
                let finalItem = SpeechQueueItem(
                    id: item.id,
                    text: res.text.isEmpty ? item.text : res.text,
                    title: item.title,
                    source: item.source,
                    eventKind: item.eventKind,
                    createdAt: item.createdAt
                )
                self.enqueue(finalItem, config: config)
            }
            return
        }

        generationID &+= 1
        let myGen = generationID
        isPausedByUser = false
        lastError = ""
        currentItem = item
        playbackState = .synthesizing
        onItemStarted?(item)

        let prefix = optionalSourcePrefix(for: item, config: config)

        playbackTask = Task { @MainActor [weak self] in
            guard let self else { return }

            if config.engine == .edgeTTS || config.engine == .customHTTP {
                await self.playSentenceStreamWithAudioQueue(
                    item: item,
                    prefix: prefix,
                    events: events,
                    config: config,
                    gen: myGen,
                    onCompleted: onCompleted
                )
            } else {
                // System voice: wait for full summary then speak cleanly.
                var finalResult: SummaryResult?
                for await ev in events {
                    if Task.isCancelled || self.generationID != myGen { return }
                    if case .completed(let res) = ev {
                        finalResult = res
                    }
                }
                guard let res = finalResult, !Task.isCancelled, self.generationID == myGen else { return }
                let text = res.text.isEmpty ? item.text : res.text
                self.recordHistory(text)
                self.updateCurrentItemText(text)
                onCompleted(res)
                let spoken = prefix.map { "\($0)\(text)" } ?? text
                await self.playWithSystemVoice(spoken, config: config, gen: myGen)
            }

            self.handleItemFinished(item: item, config: config, gen: myGen)
        }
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
            streamingPlayer?.pause()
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
            streamingPlayer?.resume()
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

        if let player = streamingPlayer {
            streamingPlayer = nil
            player.stopImmediately()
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
                await self.playWithStreamingTTS(
                    spokenText,
                    engineKind: .edgeTTS,
                    errorLabel: "Edge-TTS",
                    formatHint: "mp3",
                    applyVolume: false,
                    config: config,
                    gen: myGen
                ) { segment in
                    EdgeTTS.synthesizeStream(
                        text: segment,
                        voice: config.voice,
                        rate: config.rate,
                        volume: config.volume,
                        pitch: config.pitch,
                        proxyMode: config.proxyMode,
                        timeout: config.synthTimeout
                    )
                }
                self.handleItemFinished(item: item, config: config, gen: myGen)
            }
        case .customHTTP:
            playbackState = .synthesizing
            // Resolve Keychain API key ONCE per utterance instead of per chunk.
            let cachedAPIKey = KeychainStore.read(.httpTTSAPIKey) ?? ""
            playbackTask = Task { [weak self] in
                guard let self else { return }
                await self.playWithStreamingTTS(
                    spokenText,
                    engineKind: .customHTTP,
                    errorLabel: "HTTP TTS",
                    formatHint: config.httpTTSFormat,
                    applyVolume: true,
                    config: config,
                    gen: myGen
                ) { segment in
                    OpenAICompatibleTTS.synthesizeStream(
                        text: segment,
                        baseURL: config.httpTTSBaseURL,
                        model: config.httpTTSModel,
                        voice: config.httpTTSVoice,
                        responseFormat: config.httpTTSFormat,
                        rate: config.rate,
                        proxyMode: config.proxyMode,
                        timeout: config.synthTimeout,
                        apiKey: cachedAPIKey
                    )
                }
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

    private func optionalSourcePrefix(for item: SpeechQueueItem, config: VoiceConfig) -> String? {
        guard config.announceSourcePrefix,
              item.eventKind != .test,
              let src = item.source?.trimmingCharacters(in: .whitespacesAndNewlines),
              !src.isEmpty else {
            return nil
        }
        let sourceChanged = lastCompletedSource != nil && lastCompletedSource != src
        let hasBacklog = !pendingQueue.isEmpty
        guard (sourceChanged || hasBacklog), !item.text.hasPrefix(src) else {
            return nil
        }
        return "\(src)："
    }

    private func formattedSpokenText(for item: SpeechQueueItem, config: VoiceConfig) -> String {
        guard let prefix = optionalSourcePrefix(for: item, config: config) else {
            return item.text
        }
        return "\(prefix)\(item.text)"
    }

    private func playSentenceStreamWithAudioQueue(
        item: SpeechQueueItem,
        prefix: String?,
        events: AsyncStream<SummaryStreamEvent>,
        config: VoiceConfig,
        gen: UInt64,
        onCompleted: @escaping @MainActor (SummaryResult) -> Void
    ) async {
        let engineKind = config.engine
        let formatHint = engineKind == .edgeTTS ? "mp3" : config.httpTTSFormat
        let playerVolume: Float = engineKind == .customHTTP
            ? min(1.0, max(0.05, Float(1.0 + ProsodyParser.parsePercent(config.volume, fallback: 0.0) / 100.0)))
            : 1.0
        let cachedAPIKey = engineKind == .customHTTP ? (KeychainStore.read(.httpTTSAPIKey) ?? "") : ""

        let player: StreamingAudioPlayer
        do {
            player = try StreamingAudioPlayer(
                fileTypeHint: StreamingAudioPlayer.fileTypeHint(forFormat: formatHint),
                volume: playerVolume
            )
        } catch {
            lastError = error.localizedDescription
            VoicePaths.logError("创建流式播放器失败: \(lastError)")
            return
        }
        self.streamingPlayer = player
        self.activeEngineKind = engineKind
        defer {
            if self.streamingPlayer === player {
                self.streamingPlayer = nil
            }
        }

        var emittedSentenceCount = 0
        var accumulatedText = ""
        var prefixApplied = false
        var sawError = false

        for await ev in events {
            if Task.isCancelled || generationID != gen {
                player.stopImmediately()
                return
            }
            switch ev {
            case .sentence(let rawSentence):
                let trimmed = rawSentence.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let segment = (!prefixApplied && prefix != nil) ? "\(prefix!)\(trimmed)" : trimmed
                prefixApplied = true
                emittedSentenceCount += 1
                accumulatedText = accumulatedText.isEmpty ? trimmed : "\(accumulatedText) \(trimmed)"
                updateCurrentItemText(accumulatedText)

                let stream: AsyncThrowingStream<Data, Error> = (engineKind == .edgeTTS)
                    ? EdgeTTS.synthesizeStream(
                        text: segment,
                        voice: config.voice,
                        rate: config.rate,
                        volume: config.volume,
                        pitch: config.pitch,
                        proxyMode: config.proxyMode,
                        timeout: config.synthTimeout
                    )
                    : OpenAICompatibleTTS.synthesizeStream(
                        text: segment,
                        baseURL: config.httpTTSBaseURL,
                        model: config.httpTTSModel,
                        voice: config.httpTTSVoice,
                        responseFormat: config.httpTTSFormat,
                        rate: config.rate,
                        proxyMode: config.proxyMode,
                        timeout: config.synthTimeout,
                        apiKey: cachedAPIKey
                    )

                do {
                    for try await chunk in stream {
                        if Task.isCancelled || generationID != gen {
                            player.stopImmediately()
                            return
                        }
                        if playbackState == .synthesizing {
                            playbackState = isPausedByUser ? .paused : .playing
                        }
                        try player.feed(chunk)
                    }
                } catch is CancellationError {
                    player.stopImmediately()
                    return
                } catch {
                    sawError = true
                    let msg = error.localizedDescription
                    lastError = msg
                    VoicePaths.logError("流式摘要合成失败: \(msg)")
                    player.stopImmediately()
                    if config.fallbackToSay {
                        await playWithSystemVoice(segment, config: config, gen: gen)
                    }
                    return
                }

            case .completed(let res):
                let finalText = res.text.isEmpty ? (accumulatedText.isEmpty ? item.text : accumulatedText) : res.text
                recordHistory(finalText)
                updateCurrentItemText(finalText)
                onCompleted(res)

                if emittedSentenceCount == 0 && !sawError {
                    let segment = prefix.map { "\($0)\(finalText)" } ?? finalText
                    player.stopImmediately()
                    if self.streamingPlayer === player { self.streamingPlayer = nil }
                    await playWithStreamingTTS(
                        segment,
                        engineKind: engineKind,
                        errorLabel: engineKind == .edgeTTS ? "Edge-TTS" : "HTTP TTS",
                        formatHint: formatHint,
                        applyVolume: engineKind == .customHTTP,
                        config: config,
                        gen: gen
                    ) { seg in
                        (engineKind == .edgeTTS)
                            ? EdgeTTS.synthesizeStream(
                                text: seg,
                                voice: config.voice,
                                rate: config.rate,
                                volume: config.volume,
                                pitch: config.pitch,
                                proxyMode: config.proxyMode,
                                timeout: config.synthTimeout
                            )
                            : OpenAICompatibleTTS.synthesizeStream(
                                text: seg,
                                baseURL: config.httpTTSBaseURL,
                                model: config.httpTTSModel,
                                voice: config.httpTTSVoice,
                                responseFormat: config.httpTTSFormat,
                                rate: config.rate,
                                proxyMode: config.proxyMode,
                                timeout: config.synthTimeout,
                                apiKey: cachedAPIKey
                            )
                    }
                    return
                }
            }
        }

        if Task.isCancelled || generationID != gen {
            player.stopImmediately()
            return
        }
        player.finishInput()
        await player.waitUntilFinished()
    }

    private func playWithStreamingTTS(
        _ text: String,
        engineKind: VoiceEngine,
        errorLabel: String,
        formatHint: String,
        applyVolume: Bool,
        config: VoiceConfig,
        gen: UInt64,
        makeStream: @escaping @Sendable (String) -> AsyncThrowingStream<Data, Error>
    ) async {
        // Single stream for normal replies; gapless sequential segments over the SAME reused socket for very long text.
        let segments = TextCleaner.splitForStreamingSegments(text, maxSegmentChars: 1200)
        guard !segments.isEmpty else { return }

        let playerVolume: Float = applyVolume
            ? min(1.0, max(0.05, Float(1.0 + ProsodyParser.parsePercent(config.volume, fallback: 0.0) / 100.0)))
            : 1.0

        let player: StreamingAudioPlayer
        do {
            player = try StreamingAudioPlayer(
                fileTypeHint: StreamingAudioPlayer.fileTypeHint(forFormat: formatHint),
                volume: playerVolume
            )
        } catch {
            lastError = error.localizedDescription
            VoicePaths.logError("创建流式播放器失败: \(lastError)")
            if config.fallbackToSay {
                await playWithSystemVoice(text, config: config, gen: gen)
            }
            return
        }

        self.streamingPlayer = player
        self.activeEngineKind = engineKind
        defer {
            if self.streamingPlayer === player {
                self.streamingPlayer = nil
            }
        }

        var fedAnyAudio = false
        for (index, segment) in segments.enumerated() {
            if Task.isCancelled || generationID != gen {
                player.stopImmediately()
                return
            }
            do {
                let stream = makeStream(segment)
                for try await chunk in stream {
                    if Task.isCancelled || generationID != gen {
                        player.stopImmediately()
                        return
                    }
                    if !chunk.isEmpty {
                        fedAnyAudio = true
                        if playbackState == .synthesizing {
                            playbackState = isPausedByUser ? .paused : .playing
                        }
                        try player.feed(chunk)
                    }
                }
            } catch is CancellationError {
                player.stopImmediately()
                return
            } catch {
                if Task.isCancelled || generationID != gen {
                    player.stopImmediately()
                    return
                }
                let msg = error.localizedDescription
                lastError = msg
                VoicePaths.logError("\(errorLabel) 失败: \(msg)")
                if !fedAnyAudio {
                    player.stopImmediately()
                    if config.fallbackToSay {
                        let remainingText = segments[index...].joined(separator: " ")
                        await playWithSystemVoice(remainingText, config: config, gen: gen)
                    }
                    return
                }
                // Partial audio already playing; drain gracefully before falling back if needed.
                player.finishInput()
                await player.waitUntilFinished()
                if config.fallbackToSay && index + 1 < segments.count {
                    let remainingText = segments[(index + 1)...].joined(separator: " ")
                    await playWithSystemVoice(remainingText, config: config, gen: gen)
                }
                return
            }
        }

        if Task.isCancelled || generationID != gen {
            player.stopImmediately()
            return
        }
        player.finishInput()
        await player.waitUntilFinished()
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
