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

@MainActor
public final class SpeechEngine: NSObject, ObservableObject {
    @Published public private(set) var playbackState: PlaybackState = .idle
    @Published public private(set) var lastSpokenText: String = ""
    @Published public private(set) var recentHistory: [String] = []
    @Published public private(set) var lastError: String = ""

    private let synthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var audioContinuation: CheckedContinuation<Void, Never>?
    private var synthContinuation: CheckedContinuation<Void, Never>?
    private var playbackTask: Task<Void, Never>?
    private var generationID: UInt64 = 0
    private var isPausedByUser = false
    private var activeEngineKind: VoiceEngine?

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

    public func speak(_ text: String, config: VoiceConfig, recordHistory: Bool = true) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        stop()
        generationID &+= 1
        let myGen = generationID
        isPausedByUser = false
        lastError = ""
        lastSpokenText = trimmed

        if recordHistory {
            recentHistory.removeAll { $0 == trimmed }
            recentHistory.insert(trimmed, at: 0)
            if recentHistory.count > 5 {
                recentHistory = Array(recentHistory.prefix(5))
            }
        }

        if config.engine == .macOSSay {
            playbackTask = Task { [weak self] in
                guard let self else { return }
                await self.playWithSystemVoice(trimmed, config: config, gen: myGen)
                if self.generationID == myGen {
                    self.playbackState = .idle
                    self.activeEngineKind = nil
                }
            }
        } else {
            playbackState = .synthesizing
            playbackTask = Task { [weak self] in
                guard let self else { return }
                await self.playWithEdgeTTS(trimmed, config: config, gen: myGen)
                if self.generationID == myGen {
                    self.playbackState = .idle
                    self.activeEngineKind = nil
                }
            }
        }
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

    public func pause() {
        guard playbackState == .playing else { return }
        isPausedByUser = true
        if activeEngineKind == .edgeTTS {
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
        if activeEngineKind == .edgeTTS {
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

    private func playWithEdgeTTS(_ text: String, config: VoiceConfig, gen: UInt64) async {
        let chunks = TextCleaner.splitForPipelining(text)
        guard !chunks.isEmpty else { return }

        let tasks = chunks.map { chunk in
            Task<Data, Error> {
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
        defer {
            for task in tasks {
                task.cancel()
            }
        }

        for (index, task) in tasks.enumerated() {
            if Task.isCancelled || generationID != gen { return }
            do {
                let mp3Data = try await task.value
                if Task.isCancelled || generationID != gen { return }
                guard !mp3Data.isEmpty else { continue }
                activeEngineKind = .edgeTTS
                playbackState = isPausedByUser ? .paused : .playing
                try await playMP3Data(mp3Data, gen: gen)
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled || generationID != gen { return }
                let msg = error.localizedDescription
                lastError = msg
                VoicePaths.logError("Edge-TTS 失败: \(msg)")
                if config.fallbackToSay {
                    let remainingText = chunks[index...].joined(separator: " ")
                    await playWithSystemVoice(remainingText, config: config, gen: gen)
                }
                return
            }
        }
    }

    private func playMP3Data(_ data: Data, gen: UInt64) async throws {
        let player = try AVAudioPlayer(data: data)
        player.delegate = self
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
