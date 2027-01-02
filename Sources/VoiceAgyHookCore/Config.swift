import Darwin
import Foundation

public enum VoiceEngine: String, Codable, CaseIterable, Sendable {
    case edgeTTS = "edge-tts"
    case macOSSay = "macos-say"
    case customHTTP = "custom-http"

    public var displayName: String {
        switch self {
        case .edgeTTS: return "Edge-TTS"
        case .macOSSay: return "macOS 原生"
        case .customHTTP: return "HTTP TTS"
        }
    }
}

public enum SpeechMode: String, Codable, CaseIterable, Sendable {
    case aiSummary = "ai-summary"
    case summary
    case lead
    case full

    public var displayName: String {
        switch self {
        case .aiSummary: return "AI摘要"
        case .summary: return "精简"
        case .lead: return "首段"
        case .full: return "全文"
        }
    }
}

public enum SummaryProvider: String, Codable, CaseIterable, Sendable {
    case auto = "auto"
    case appleFM = "apple-fm"
    case openaiCompat = "openai-compat"
    case heuristic = "heuristic"

    public var displayName: String {
        switch self {
        case .auto: return "自动"
        case .appleFM: return "Apple 端侧"
        case .openaiCompat: return "兼容 LLM"
        case .heuristic: return "本地启发式"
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

public enum QueueBehavior: String, Codable, CaseIterable, Sendable {
    case queue = "queue"
    case interrupt = "interrupt"

    public var displayName: String {
        switch self {
        case .queue: return "顺序排队"
        case .interrupt: return "立即打断"
        }
    }
}

public enum ForegroundPolicy: String, Codable, CaseIterable, Sendable {
    case alwaysSpeak = "always-speak"
    case bannerOnly = "banner-only"
    case silent = "silent"

    public var displayName: String {
        switch self {
        case .alwaysSpeak: return "始终播报"
        case .bannerOnly: return "仅弹横幅"
        case .silent: return "静默跳过"
        }
    }
}

public enum BannerPosition: String, Codable, CaseIterable, Sendable {
    case topRight = "top-right"
    case topCenter = "top-center"

    public var displayName: String {
        switch self {
        case .topRight: return "右上角"
        case .topCenter: return "顶部居中"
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
    public static let defaultForegroundBundleIDs = ["com.google.antigravity"]
    public static let defaultBannerDuration: Double = 6.0
    public static let defaultSummaryTimeout: Double = 3.5
    public static let defaultHTTPTTSBaseURL = "http://127.0.0.1:8000/v1/audio/speech"
    public static let defaultHTTPTTSModel = "kokoro"
    public static let defaultHTTPTTSVoice = "zf_xiaoxiao"
    public static let defaultHTTPTTSFormat = "mp3"
    public static let supportedHTTPTTSFormats = ["mp3", "wav", "aac", "flac"]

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
    public var queueBehavior: QueueBehavior
    public var announceSourcePrefix: Bool
    public var headphonesOnly: Bool
    public var muteDuringMeeting: Bool
    public var foregroundPolicy: ForegroundPolicy
    public var foregroundBundleIDs: [String]
    public var bannerEnabled: Bool
    public var bannerPosition: BannerPosition
    public var bannerDuration: Double
    public var preferSpokenTag: Bool
    public var summaryProvider: SummaryProvider
    public var summaryBaseURL: String
    public var summaryModel: String
    public var summaryTimeout: Double
    public var httpTTSBaseURL: String
    public var httpTTSModel: String
    public var httpTTSVoice: String
    public var httpTTSFormat: String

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
        case queueBehavior = "queue_behavior"
        case announceSourcePrefix = "announce_source_prefix"
        case headphonesOnly = "headphones_only"
        case muteDuringMeeting = "mute_during_meeting"
        case foregroundPolicy = "foreground_policy"
        case foregroundBundleIDs = "foreground_bundle_ids"
        case bannerEnabled = "banner_enabled"
        case bannerPosition = "banner_position"
        case bannerDuration = "banner_duration"
        case preferSpokenTag = "prefer_spoken_tag"
        case summaryProvider = "summary_provider"
        case summaryBaseURL = "summary_base_url"
        case summaryModel = "summary_model"
        case summaryTimeout = "summary_timeout"
        case httpTTSBaseURL = "http_tts_base_url"
        case httpTTSModel = "http_tts_model"
        case httpTTSVoice = "http_tts_voice"
        case httpTTSFormat = "http_tts_format"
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
        favoriteVoices: [String] = [],
        queueBehavior: QueueBehavior = .queue,
        announceSourcePrefix: Bool = true,
        headphonesOnly: Bool = false,
        muteDuringMeeting: Bool = true,
        foregroundPolicy: ForegroundPolicy = .alwaysSpeak,
        foregroundBundleIDs: [String] = Self.defaultForegroundBundleIDs,
        bannerEnabled: Bool = true,
        bannerPosition: BannerPosition = .topRight,
        bannerDuration: Double = Self.defaultBannerDuration,
        preferSpokenTag: Bool = true,
        summaryProvider: SummaryProvider = .auto,
        summaryBaseURL: String = "",
        summaryModel: String = "",
        summaryTimeout: Double = Self.defaultSummaryTimeout,
        httpTTSBaseURL: String = Self.defaultHTTPTTSBaseURL,
        httpTTSModel: String = Self.defaultHTTPTTSModel,
        httpTTSVoice: String = Self.defaultHTTPTTSVoice,
        httpTTSFormat: String = Self.defaultHTTPTTSFormat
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
        self.queueBehavior = queueBehavior
        self.announceSourcePrefix = announceSourcePrefix
        self.headphonesOnly = headphonesOnly
        self.muteDuringMeeting = muteDuringMeeting
        self.foregroundPolicy = foregroundPolicy
        self.foregroundBundleIDs = foregroundBundleIDs.isEmpty ? Self.defaultForegroundBundleIDs : foregroundBundleIDs
        self.bannerEnabled = bannerEnabled
        self.bannerPosition = bannerPosition
        self.bannerDuration = Self.clampBannerDuration(bannerDuration)
        self.preferSpokenTag = preferSpokenTag
        self.summaryProvider = summaryProvider
        self.summaryBaseURL = summaryBaseURL
        self.summaryModel = summaryModel
        self.summaryTimeout = Self.clampSummaryTimeout(summaryTimeout)
        self.httpTTSBaseURL = httpTTSBaseURL
        self.httpTTSModel = httpTTSModel
        self.httpTTSVoice = httpTTSVoice
        self.httpTTSFormat = Self.normalizeHTTPTTSFormat(httpTTSFormat)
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
        if let rawQueue = try? c.decode(String.self, forKey: .queueBehavior),
           let parsedQueue = QueueBehavior(rawValue: rawQueue) {
            queueBehavior = parsedQueue
        } else {
            queueBehavior = .queue
        }
        announceSourcePrefix = (try? c.decode(Bool.self, forKey: .announceSourcePrefix)) ?? true
        headphonesOnly = (try? c.decode(Bool.self, forKey: .headphonesOnly)) ?? false
        muteDuringMeeting = (try? c.decode(Bool.self, forKey: .muteDuringMeeting)) ?? true
        if let rawForeground = try? c.decode(String.self, forKey: .foregroundPolicy),
           let parsedForeground = ForegroundPolicy(rawValue: rawForeground) {
            foregroundPolicy = parsedForeground
        } else {
            foregroundPolicy = .alwaysSpeak
        }
        let decodedBundleIDs = (try? c.decode([String].self, forKey: .foregroundBundleIDs)) ?? Self.defaultForegroundBundleIDs
        foregroundBundleIDs = decodedBundleIDs.isEmpty ? Self.defaultForegroundBundleIDs : decodedBundleIDs
        bannerEnabled = (try? c.decode(Bool.self, forKey: .bannerEnabled)) ?? true
        if let rawPos = try? c.decode(String.self, forKey: .bannerPosition),
           let parsedPos = BannerPosition(rawValue: rawPos) {
            bannerPosition = parsedPos
        } else {
            bannerPosition = .topRight
        }
        let decodedBannerDuration = (try? c.decode(Double.self, forKey: .bannerDuration)) ?? Self.defaultBannerDuration
        bannerDuration = Self.clampBannerDuration(decodedBannerDuration)
        preferSpokenTag = (try? c.decode(Bool.self, forKey: .preferSpokenTag)) ?? true
        if let rawSummaryProvider = try? c.decode(String.self, forKey: .summaryProvider),
           let parsedSummaryProvider = SummaryProvider(rawValue: rawSummaryProvider) {
            summaryProvider = parsedSummaryProvider
        } else {
            summaryProvider = .auto
        }
        summaryBaseURL = (try? c.decode(String.self, forKey: .summaryBaseURL)) ?? ""
        summaryModel = (try? c.decode(String.self, forKey: .summaryModel)) ?? ""
        let decodedSummaryTimeout = (try? c.decode(Double.self, forKey: .summaryTimeout)) ?? Self.defaultSummaryTimeout
        summaryTimeout = Self.clampSummaryTimeout(decodedSummaryTimeout)
        httpTTSBaseURL = (try? c.decode(String.self, forKey: .httpTTSBaseURL)) ?? Self.defaultHTTPTTSBaseURL
        httpTTSModel = (try? c.decode(String.self, forKey: .httpTTSModel)) ?? Self.defaultHTTPTTSModel
        httpTTSVoice = (try? c.decode(String.self, forKey: .httpTTSVoice)) ?? Self.defaultHTTPTTSVoice
        let decodedFormat = (try? c.decode(String.self, forKey: .httpTTSFormat)) ?? Self.defaultHTTPTTSFormat
        httpTTSFormat = Self.normalizeHTTPTTSFormat(decodedFormat)
    }

    public static func clampTimeout(_ value: Double) -> Double {
        guard value.isFinite else { return defaultSynthTimeout }
        return min(30.0, max(2.0, value))
    }

    public static func clampBannerDuration(_ value: Double) -> Double {
        guard value.isFinite else { return defaultBannerDuration }
        return min(20.0, max(2.0, value))
    }

    public static func clampSummaryTimeout(_ value: Double) -> Double {
        guard value.isFinite else { return defaultSummaryTimeout }
        return min(10.0, max(1.5, value))
    }

    public static func normalizeHTTPTTSFormat(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return supportedHTTPTTSFormats.contains(lower) ? lower : defaultHTTPTTSFormat
    }

    public var activeVoice: String {
        switch engine {
        case .edgeTTS: return voice
        case .macOSSay: return sayVoice
        case .customHTTP: return httpTTSVoice
        }
    }

    public struct FileStatSignature: Equatable, Sendable {
        public let mtimeSec: Int
        public let mtimeNsec: Int
        public let ino: UInt64
        public let size: Int64

        public init(mtimeSec: Int, mtimeNsec: Int, ino: UInt64, size: Int64) {
            self.mtimeSec = mtimeSec
            self.mtimeNsec = mtimeNsec
            self.ino = ino
            self.size = size
        }
    }

    public static func fileSignature(at url: URL = VoicePaths.stateURL()) -> FileStatSignature? {
        var st = stat()
        guard url.path.withCString({ stat($0, &st) }) == 0 else {
            return nil
        }
        return FileStatSignature(
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            ino: UInt64(st.st_ino),
            size: Int64(st.st_size)
        )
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
