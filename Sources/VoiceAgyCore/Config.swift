import Foundation

public enum VoiceEngine: String, Codable, CaseIterable, Sendable {
    case edgeTTS = "edge-tts"
    case macOSSay = "macos-say"

    public var displayName: String {
        switch self {
        case .edgeTTS: return "Edge-TTS"
        case .macOSSay: return "macOS 原生"
        }
    }
}

public enum SpeechMode: String, Codable, CaseIterable, Sendable {
    case summary
    case lead
    case full

    public var displayName: String {
        switch self {
        case .summary: return "精简要点"
        case .lead: return "首段结论"
        case .full: return "全文朗读"
        }
    }
}

public enum ProxyMode: String, Codable, CaseIterable, Sendable {
    case system
    case direct

    public var displayName: String {
        switch self {
        case .system: return "跟随系统"
        case .direct: return "强制直连"
        }
    }
}

public enum VoicePaths {
    public static func configDir() -> URL {
        if let override = ProcessInfo.processInfo.environment["VOICE_AGY_CONFIG_DIR"],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/voice-agy", isDirectory: true)
    }

    public static func stateURL() -> URL {
        configDir().appendingPathComponent("state.json")
    }

    public static func socketURL() -> URL {
        configDir().appendingPathComponent("daemon.sock")
    }

    public static func voicesCacheURL() -> URL {
        configDir().appendingPathComponent("voices_cache.json")
    }

    public static func errorLogURL() -> URL {
        configDir().appendingPathComponent("last_error.log")
    }

    public static func ensureConfigDir() throws {
        try FileManager.default.createDirectory(
            at: configDir(),
            withIntermediateDirectories: true
        )
    }

    public static func logError(_ message: String) {
        do {
            try ensureConfigDir()
            let formatter = ISO8601DateFormatter()
            let line = "[\(formatter.string(from: Date()))] \(message)\n"
            try line.write(to: errorLogURL(), atomically: true, encoding: .utf8)
        } catch {
            // Best-effort logging only.
        }
    }
}

public struct VoiceConfig: Codable, Equatable, Sendable {
    public static let defaultVoice = "zh-CN-XiaoxiaoNeural"
    public static let defaultSayVoice = "Tingting"
    public static let defaultRate = "+15%"
    public static let defaultVolume = "+0%"
    public static let defaultPitch = "+0Hz"
    public static let defaultMaxChars = 300
    public static let defaultSynthTimeout: Double = 6.0
    public static let defaultTruncationSuffix = "。详细内容请看屏幕。"

    public var enabled: Bool
    public var engine: VoiceEngine
    public var voice: String
    public var sayVoice: String
    public var rate: String
    public var volume: String
    public var pitch: String
    public var maxChars: Int
    public var fallbackToSay: Bool
    public var synthTimeout: Double
    public var speechMode: SpeechMode
    public var proxyMode: ProxyMode
    public var skipCodeOnly: Bool
    public var truncationSuffix: String
    public var notifyOnReply: Bool
    public var notifyOnQuestion: Bool
    public var notifyOnError: Bool
    public var interruptOnNewTurn: Bool
    public var favoriteVoices: [String]

    enum CodingKeys: String, CodingKey {
        case enabled
        case engine
        case voice
        case sayVoice = "say_voice"
        case rate
        case volume
        case pitch
        case maxChars = "max_chars"
        case fallbackToSay = "fallback_to_say"
        case synthTimeout = "synth_timeout"
        case speechMode = "speech_mode"
        case proxyMode = "proxy_mode"
        case skipCodeOnly = "skip_code_only"
        case truncationSuffix = "truncation_suffix"
        case notifyOnReply = "notify_on_reply"
        case notifyOnQuestion = "notify_on_question"
        case notifyOnError = "notify_on_error"
        case interruptOnNewTurn = "interrupt_on_new_turn"
        case favoriteVoices = "favorite_voices"
    }

    public init(
        enabled: Bool = true,
        engine: VoiceEngine = .edgeTTS,
        voice: String = Self.defaultVoice,
        sayVoice: String = Self.defaultSayVoice,
        rate: String = Self.defaultRate,
        volume: String = Self.defaultVolume,
        pitch: String = Self.defaultPitch,
        maxChars: Int = Self.defaultMaxChars,
        fallbackToSay: Bool = true,
        synthTimeout: Double = Self.defaultSynthTimeout,
        speechMode: SpeechMode = .summary,
        proxyMode: ProxyMode = .system,
        skipCodeOnly: Bool = false,
        truncationSuffix: String = Self.defaultTruncationSuffix,
        notifyOnReply: Bool = true,
        notifyOnQuestion: Bool = true,
        notifyOnError: Bool = true,
        interruptOnNewTurn: Bool = true,
        favoriteVoices: [String] = []
    ) {
        self.enabled = enabled
        self.engine = engine
        self.voice = voice
        self.sayVoice = sayVoice
        self.rate = rate
        self.volume = volume
        self.pitch = pitch
        self.maxChars = maxChars
        self.fallbackToSay = fallbackToSay
        self.synthTimeout = Self.clampTimeout(synthTimeout)
        self.speechMode = speechMode
        self.proxyMode = proxyMode
        self.skipCodeOnly = skipCodeOnly
        self.truncationSuffix = truncationSuffix
        self.notifyOnReply = notifyOnReply
        self.notifyOnQuestion = notifyOnQuestion
        self.notifyOnError = notifyOnError
        self.interruptOnNewTurn = interruptOnNewTurn
        self.favoriteVoices = favoriteVoices
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        if let rawEngine = try? c.decode(String.self, forKey: .engine),
           let parsed = VoiceEngine(rawValue: rawEngine) {
            engine = parsed
        } else {
            engine = .edgeTTS
        }
        voice = (try? c.decode(String.self, forKey: .voice)) ?? Self.defaultVoice
        sayVoice = (try? c.decode(String.self, forKey: .sayVoice)) ?? Self.defaultSayVoice
        rate = (try? c.decode(String.self, forKey: .rate)) ?? Self.defaultRate
        volume = (try? c.decode(String.self, forKey: .volume)) ?? Self.defaultVolume
        pitch = (try? c.decode(String.self, forKey: .pitch)) ?? Self.defaultPitch
        maxChars = max(0, (try? c.decode(Int.self, forKey: .maxChars)) ?? Self.defaultMaxChars)
        fallbackToSay = (try? c.decode(Bool.self, forKey: .fallbackToSay)) ?? true
        let decodedTimeout = (try? c.decode(Double.self, forKey: .synthTimeout)) ?? Self.defaultSynthTimeout
        synthTimeout = Self.clampTimeout(decodedTimeout)
        if let rawMode = try? c.decode(String.self, forKey: .speechMode),
           let parsedMode = SpeechMode(rawValue: rawMode) {
            speechMode = parsedMode
        } else {
            speechMode = .summary
        }
        if let rawProxy = try? c.decode(String.self, forKey: .proxyMode),
           let parsedProxy = ProxyMode(rawValue: rawProxy) {
            proxyMode = parsedProxy
        } else {
            proxyMode = .system
        }
        skipCodeOnly = (try? c.decode(Bool.self, forKey: .skipCodeOnly)) ?? false
        truncationSuffix = (try? c.decode(String.self, forKey: .truncationSuffix)) ?? Self.defaultTruncationSuffix
        notifyOnReply = (try? c.decode(Bool.self, forKey: .notifyOnReply)) ?? true
        notifyOnQuestion = (try? c.decode(Bool.self, forKey: .notifyOnQuestion)) ?? true
        notifyOnError = (try? c.decode(Bool.self, forKey: .notifyOnError)) ?? true
        interruptOnNewTurn = (try? c.decode(Bool.self, forKey: .interruptOnNewTurn)) ?? true
        favoriteVoices = (try? c.decode([String].self, forKey: .favoriteVoices)) ?? []
    }

    public static func clampTimeout(_ value: Double) -> Double {
        guard value.isFinite else { return defaultSynthTimeout }
        return min(30.0, max(2.0, value))
    }

    public var activeVoice: String {
        engine == .macOSSay ? sayVoice : voice
    }

    public static func load(from url: URL = VoicePaths.stateURL()) -> VoiceConfig {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return VoiceConfig()
        }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(VoiceConfig.self, from: data)
        } catch {
            return VoiceConfig()
        }
    }

    public func save(to url: URL = VoicePaths.stateURL()) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(self)
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
    }
}

public enum ProsodyParser {
    public static func parsePercent(_ value: String, fallback: Double = 0.0) -> Double {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "%", with: "")
        return Double(trimmed) ?? fallback
    }

    public static func formatPercent(_ value: Double) -> String {
        let intVal = Int(value.rounded())
        return intVal >= 0 ? "+\(intVal)%" : "\(intVal)%"
    }

    public static func parseHz(_ value: String, fallback: Double = 0.0) -> Double {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "Hz", with: "", options: .caseInsensitive)
        return Double(trimmed) ?? fallback
    }

    public static func formatHz(_ value: Double) -> String {
        let intVal = Int(value.rounded())
        return intVal >= 0 ? "+\(intVal)Hz" : "\(intVal)Hz"
    }

    public static func isValidPercent(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"^[+-]?\d+%$"#, options: .regularExpression) != nil else {
            return false
        }
        return true
    }

    public static func isValidHz(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"^[+-]?\d+Hz$"#, options: [.regularExpression, .caseInsensitive]) != nil else {
            return false
        }
        return true
    }
}
