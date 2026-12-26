import Foundation

public struct EdgeVoiceInfo: Codable, Identifiable, Hashable, Sendable {
    public var id: String { shortName }
    public let shortName: String
    public let friendlyName: String
    public let locale: String
    public let gender: String
    public let personalities: [String]

    public init(
        shortName: String,
        friendlyName: String,
        locale: String,
        gender: String,
        personalities: [String] = []
    ) {
        self.shortName = shortName
        self.friendlyName = friendlyName
        self.locale = locale
        self.gender = gender
        self.personalities = personalities
    }

    public var isChinese: Bool {
        locale.lowercased().hasPrefix("zh-")
    }

    public var isMultilingual: Bool {
        shortName.contains("Multilingual")
    }

    public var isEnglish: Bool {
        locale.lowercased().hasPrefix("en-")
    }

    public var displayTitle: String {
        if let short = shortName.split(separator: "-").last {
            return String(short).replacingOccurrences(of: "Neural", with: "")
        }
        return shortName
    }

    public var displaySubtitle: String {
        let genderLabel = gender == "Female" ? "女" : (gender == "Male" ? "男" : gender)
        let style = personalities.prefix(2).joined(separator: "·")
        if style.isEmpty {
            return "\(locale) · \(genderLabel)"
        }
        return "\(locale) · \(genderLabel) · \(style)"
    }
}

public enum EdgeTTSError: LocalizedError, Sendable {
    case invalidURL
    case timeout(Double)
    case httpError(Int, String?)
    case noAudioReceived
    case protocolError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Edge-TTS 请求地址无效"
        case .timeout(let sec): return "Edge-TTS 请求超时（\(String(format: "%.1f", sec))s）"
        case .httpError(let code, let detail): return "Edge-TTS HTTP 错误 \(code)\(detail.map { ": \($0)" } ?? "")"
        case .noAudioReceived: return "Edge-TTS 未返回音频数据"
        case .protocolError(let msg): return "Edge-TTS 协议错误: \(msg)"
        }
    }
}

private struct VoiceListCache: Codable {
    let updatedAt: TimeInterval
    let voices: [EdgeVoiceInfo]
}

private struct RawEdgeVoice: Codable {
    struct VoiceTag: Codable {
        let VoicePersonalities: [String]?
    }
    let ShortName: String
    let FriendlyName: String?
    let Locale: String
    let Gender: String?
    let VoiceTag: VoiceTag?
}

public enum EdgeTTS {
    private static let cacheTTL: TimeInterval = 24 * 60 * 60

    public static let builtinFallbackVoices: [EdgeVoiceInfo] = [
        EdgeVoiceInfo(shortName: "zh-CN-XiaoxiaoNeural", friendlyName: "Xiaoxiao", locale: "zh-CN", gender: "Female", personalities: ["Warm"]),
        EdgeVoiceInfo(shortName: "zh-CN-YunxiNeural", friendlyName: "Yunxi", locale: "zh-CN", gender: "Male", personalities: ["Lively", "Sunshine"]),
        EdgeVoiceInfo(shortName: "zh-CN-XiaoyiNeural", friendlyName: "Xiaoyi", locale: "zh-CN", gender: "Female", personalities: ["Lively"]),
        EdgeVoiceInfo(shortName: "zh-CN-YunjianNeural", friendlyName: "Yunjian", locale: "zh-CN", gender: "Male", personalities: ["Passion"]),
        EdgeVoiceInfo(shortName: "zh-CN-YunyangNeural", friendlyName: "Yunyang", locale: "zh-CN", gender: "Male", personalities: ["Professional"]),
        EdgeVoiceInfo(shortName: "zh-CN-YunxiaNeural", friendlyName: "Yunxia", locale: "zh-CN", gender: "Male", personalities: ["Cute"]),
        EdgeVoiceInfo(shortName: "zh-CN-liaoning-XiaobeiNeural", friendlyName: "Xiaobei", locale: "zh-CN-liaoning", gender: "Female", personalities: ["Dialect", "Humorous"]),
        EdgeVoiceInfo(shortName: "zh-CN-shaanxi-XiaoniNeural", friendlyName: "Xiaoni", locale: "zh-CN-shaanxi", gender: "Female", personalities: ["Dialect", "Bright"]),
        EdgeVoiceInfo(shortName: "zh-TW-HsiaoChenNeural", friendlyName: "HsiaoChen", locale: "zh-TW", gender: "Female", personalities: ["Friendly"]),
        EdgeVoiceInfo(shortName: "zh-TW-HsiaoYuNeural", friendlyName: "HsiaoYu", locale: "zh-TW", gender: "Female", personalities: ["Friendly"]),
        EdgeVoiceInfo(shortName: "zh-TW-YunJheNeural", friendlyName: "YunJhe", locale: "zh-TW", gender: "Male", personalities: ["Friendly"]),
        EdgeVoiceInfo(shortName: "zh-HK-HiuMaanNeural", friendlyName: "HiuMaan", locale: "zh-HK", gender: "Female", personalities: ["Friendly"]),
        EdgeVoiceInfo(shortName: "zh-HK-HiuGaaiNeural", friendlyName: "HiuGaai", locale: "zh-HK", gender: "Female", personalities: ["Friendly"]),
        EdgeVoiceInfo(shortName: "zh-HK-WanLungNeural", friendlyName: "WanLung", locale: "zh-HK", gender: "Male", personalities: ["Friendly"]),
        EdgeVoiceInfo(shortName: "en-US-AvaMultilingualNeural", friendlyName: "Ava", locale: "en-US", gender: "Female", personalities: ["Conversation", "Expressive"]),
        EdgeVoiceInfo(shortName: "en-US-AndrewMultilingualNeural", friendlyName: "Andrew", locale: "en-US", gender: "Male", personalities: ["Conversation", "Warm"]),
        EdgeVoiceInfo(shortName: "en-US-EmmaMultilingualNeural", friendlyName: "Emma", locale: "en-US", gender: "Female", personalities: ["Conversation", "Cheerful"]),
        EdgeVoiceInfo(shortName: "en-US-BrianMultilingualNeural", friendlyName: "Brian", locale: "en-US", gender: "Male", personalities: ["Conversation", "Casual"]),
        EdgeVoiceInfo(shortName: "en-AU-WilliamMultilingualNeural", friendlyName: "William", locale: "en-AU", gender: "Male", personalities: ["Friendly"]),
    ]

    public static func loadCachedVoices() -> [EdgeVoiceInfo] {
        let url = VoicePaths.voicesCacheURL()
        guard let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(VoiceListCache.self, from: data),
              !cache.voices.isEmpty else {
            return builtinFallbackVoices
        }
        return cache.voices
    }

    public static func fetchVoices(
        proxyMode: ProxyMode = .system,
        forceRefresh: Bool = false,
        timeout: TimeInterval = 8.0
    ) async throws -> [EdgeVoiceInfo] {
        let cacheURL = VoicePaths.voicesCacheURL()
        if !forceRefresh,
           let data = try? Data(contentsOf: cacheURL),
           let cache = try? JSONDecoder().decode(VoiceListCache.self, from: data),
           !cache.voices.isEmpty,
           Date().timeIntervalSince1970 - cache.updatedAt < cacheTTL {
            return cache.voices
        }

        let modesToTry: [ProxyMode] = proxyMode == .system ? [.system, .direct] : [.direct]
        var lastError: Error = EdgeTTSError.protocolError("无法拉取音色列表")

        for mode in modesToTry {
            do {
                let voices = try await fetchVoicesAttempt(proxyMode: mode, timeout: timeout)
                try? saveVoicesCache(voices)
                return voices
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private static func fetchVoicesAttempt(
        proxyMode: ProxyMode,
        timeout: TimeInterval,
        didRetrySkew: Bool = false
    ) async throws -> [EdgeVoiceInfo] {
        let gec = EdgeDRM.generateSecMsGEC()
        let urlString = "\(EdgeDRM.voiceListURL)&Sec-MS-GEC=\(gec)&Sec-MS-GEC-Version=\(EdgeDRM.secMsGecVersion)"
        guard let url = URL(string: urlString) else {
            throw EdgeTTSError.invalidURL
        }

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue("speech.platform.bing.com", forHTTPHeaderField: "Authority")
        req.setValue(EdgeDRM.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("muid=\(EdgeDRM.generateMUID());", forHTTPHeaderField: "Cookie")

        let session = makeSession(proxyMode: proxyMode, timeout: timeout)
        defer { session.finishTasksAndInvalidate() }

        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 403 && !didRetrySkew,
               let dateHeader = http.value(forHTTPHeaderField: "Date"),
               EdgeDRM.adjustClockSkew(serverDateHeader: dateHeader) {
                return try await fetchVoicesAttempt(proxyMode: proxyMode, timeout: timeout, didRetrySkew: true)
            }
            guard (200..<300).contains(http.statusCode) else {
                throw EdgeTTSError.httpError(http.statusCode, nil)
            }
        }

        let rawVoices = try JSONDecoder().decode([RawEdgeVoice].self, from: data)
        let mapped = rawVoices.map {
            EdgeVoiceInfo(
                shortName: $0.ShortName,
                friendlyName: $0.FriendlyName ?? $0.ShortName,
                locale: $0.Locale,
                gender: $0.Gender ?? "",
                personalities: $0.VoiceTag?.VoicePersonalities ?? []
            )
        }
        return sortVoices(mapped)
    }

    private static func sortVoices(_ voices: [EdgeVoiceInfo]) -> [EdgeVoiceInfo] {
        voices.sorted { a, b in
            let rankA = voiceSortRank(a)
            let rankB = voiceSortRank(b)
            if rankA != rankB { return rankA < rankB }
            return a.shortName < b.shortName
        }
    }

    private static func voiceSortRank(_ voice: EdgeVoiceInfo) -> Int {
        if voice.locale == "zh-CN" { return 0 }
        if voice.isChinese { return 1 }
        if voice.isMultilingual { return 2 }
        if voice.isEnglish { return 3 }
        return 4
    }

    private static func saveVoicesCache(_ voices: [EdgeVoiceInfo]) throws {
        try VoicePaths.ensureConfigDir()
        let cache = VoiceListCache(updatedAt: Date().timeIntervalSince1970, voices: voices)
        let data = try JSONEncoder().encode(cache)
        try data.write(to: VoicePaths.voicesCacheURL(), options: .atomic)
    }

    public static func synthesizeChunk(
        text: String,
        voice: String,
        rate: String,
        volume: String,
        pitch: String,
        proxyMode: ProxyMode,
        timeout: Double
    ) async throws -> Data {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Data() }

        let modesToTry: [ProxyMode] = proxyMode == .system ? [.system, .direct] : [.direct]
        let deadline = Date().addingTimeInterval(timeout)
        var lastError: Error = EdgeTTSError.timeout(timeout)

        for (index, mode) in modesToTry.enumerated() {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0.4 {
                break
            }
            let attemptTimeout = (modesToTry.count > 1 && index == 0)
                ? min(remaining, max(2.2, timeout * 0.6))
                : remaining

            do {
                return try await synthesizeWithTimeout(
                    text: trimmed,
                    voice: voice,
                    rate: rate,
                    volume: volume,
                    pitch: pitch,
                    proxyMode: mode,
                    timeout: attemptTimeout
                )
            } catch {
                lastError = error
                if Task.isCancelled {
                    throw CancellationError()
                }
            }
        }
        throw lastError
    }

    private static func synthesizeWithTimeout(
        text: String,
        voice: String,
        rate: String,
        volume: String,
        pitch: String,
        proxyMode: ProxyMode,
        timeout: TimeInterval
    ) async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try await synthesizeAttempt(
                    text: text,
                    voice: voice,
                    rate: rate,
                    volume: volume,
                    pitch: pitch,
                    proxyMode: proxyMode,
                    timeout: timeout
                )
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0.5, timeout) * 1_000_000_000))
                throw EdgeTTSError.timeout(timeout)
            }
            guard let result = try await group.next() else {
                throw EdgeTTSError.noAudioReceived
            }
            group.cancelAll()
            return result
        }
    }

    private static func synthesizeAttempt(
        text: String,
        voice: String,
        rate: String,
        volume: String,
        pitch: String,
        proxyMode: ProxyMode,
        timeout: TimeInterval,
        didRetrySkew: Bool = false
    ) async throws -> Data {
        let connId = EdgeDRM.generateConnectID()
        let gec = EdgeDRM.generateSecMsGEC()
        let urlString = "\(EdgeDRM.wssURL)&ConnectionId=\(connId)&Sec-MS-GEC=\(gec)&Sec-MS-GEC-Version=\(EdgeDRM.secMsGecVersion)"
        guard let url = URL(string: urlString) else {
            throw EdgeTTSError.invalidURL
        }

        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("chrome-extension://jdiccldimpdaibmpdkjnbmckianbfold", forHTTPHeaderField: "Origin")
        request.setValue(EdgeDRM.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue("muid=\(EdgeDRM.generateMUID());", forHTTPHeaderField: "Cookie")

        let session = makeSession(proxyMode: proxyMode, timeout: timeout)
        let wsTask = session.webSocketTask(with: request)
        defer {
            wsTask.cancel(with: .normalClosure, reason: nil)
            session.finishTasksAndInvalidate()
        }

        wsTask.resume()

        let timestamp = EdgeDRM.jsUTCDateString()
        let speechConfigMsg =
            "X-Timestamp:\(timestamp)\r\n" +
            "Content-Type:application/json; charset=utf-8\r\n" +
            "Path:speech.config\r\n\r\n" +
            #"{"context":{"synthesis":{"audio":{"metadataoptions":{"sentenceBoundaryEnabled":"true","wordBoundaryEnabled":"false"},"outputFormat":"audio-24khz-48kbitrate-mono-mp3"}}}}"# +
            "\r\n"

        try await wsTask.send(.string(speechConfigMsg))

        let escaped = xmlEscape(removeIncompatibleChars(text))
        let ssml =
            "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='en-US'>" +
            "<voice name='\(xmlEscape(voice))'>" +
            "<prosody pitch='\(pitch)' rate='\(rate)' volume='\(volume)'>" +
            "\(escaped)" +
            "</prosody></voice></speak>"
        let requestId = EdgeDRM.generateConnectID()
        let ssmlMsg =
            "X-RequestId:\(requestId)\r\n" +
            "Content-Type:application/ssml+xml\r\n" +
            "X-Timestamp:\(timestamp)Z\r\n" +
            "Path:ssml\r\n\r\n" +
            ssml

        try await wsTask.send(.string(ssmlMsg))

        var audioData = Data()
        var turnEnded = false

        while !turnEnded {
            if Task.isCancelled {
                throw CancellationError()
            }
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await wsTask.receive()
            } catch {
                if !didRetrySkew,
                   let http = wsTask.response as? HTTPURLResponse,
                   http.statusCode == 403,
                   let dateHeader = http.value(forHTTPHeaderField: "Date"),
                   EdgeDRM.adjustClockSkew(serverDateHeader: dateHeader) {
                    return try await synthesizeAttempt(
                        text: text,
                        voice: voice,
                        rate: rate,
                        volume: volume,
                        pitch: pitch,
                        proxyMode: proxyMode,
                        timeout: timeout,
                        didRetrySkew: true
                    )
                }
                throw error
            }

            switch message {
            case .string(let payload):
                if payload.contains("Path:turn.end") {
                    turnEnded = true
                }
            case .data(let payload):
                guard payload.count >= 2 else { continue }
                let headerLength = (Int(payload[0]) << 8) | Int(payload[1])
                let dataStart = 2 + headerLength
                guard dataStart <= payload.count else { continue }
                let headerBytes = payload.subdata(in: 2..<dataStart)
                let headerString = String(data: headerBytes, encoding: .utf8) ?? ""
                guard headerString.contains("Path:audio") else { continue }
                if dataStart < payload.count {
                    guard headerString.contains("Content-Type:audio/mpeg") else { continue }
                    audioData.append(payload.subdata(in: dataStart..<payload.count))
                }
            @unknown default:
                continue
            }
        }

        guard !audioData.isEmpty else {
            throw EdgeTTSError.noAudioReceived
        }
        return audioData
    }

    private static func makeSession(proxyMode: ProxyMode, timeout: TimeInterval) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout + 2
        if proxyMode == .direct {
            cfg.connectionProxyDictionary = [:]
        }
        return URLSession(configuration: cfg)
    }

    private static func removeIncompatibleChars(_ text: String) -> String {
        let scalars = text.unicodeScalars.map { scalar -> UnicodeScalar in
            let v = scalar.value
            if (v <= 8) || (v == 11) || (v == 12) || (v >= 14 && v <= 31) {
                return " "
            }
            return scalar
        }
        return String(String.UnicodeScalarView(scalars))
    }

    private static func xmlEscape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "'", with: "&apos;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
