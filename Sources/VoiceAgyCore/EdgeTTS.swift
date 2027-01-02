import Darwin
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

/// Persistent warm WebSocket pool with RFC 8305 Happy Eyeballs proxy/direct racing.
private actor EdgeWebSocketPool {
    struct PooledSocket {
        let task: URLSessionWebSocketTask
        let mode: ProxyMode
        let lastUsedAt: ContinuousClock.Instant
    }

    static let shared = EdgeWebSocketPool()

    private static let maxIdleAge: Duration = .seconds(45)
    private static let happyEyeballsDelay: Duration = .milliseconds(250)
    private static let preferDirectDuration: Duration = .seconds(60)

    private var idleSocket: PooledSocket?
    private var preferDirectUntil: ContinuousClock.Instant?
    private var warmUpTask: Task<Void, Never>?

    func warmUp(proxyMode: ProxyMode, timeout: TimeInterval = 6.0) {
        if let idle = idleSocket,
           idle.mode == proxyMode || proxyMode == .system,
           idle.lastUsedAt.duration(to: .now) < Self.maxIdleAge,
           idle.task.state == .running {
            return
        }
        guard warmUpTask == nil else { return }
        warmUpTask = Task {
            defer { self.clearWarmUpTask() }
            do {
                let (task, activeMode) = try await self.connectWithHappyEyeballs(proxyMode: proxyMode, timeout: timeout)
                self.release(task, mode: activeMode)
            } catch {
                // Best-effort pre-warm; synthesis path will connect on demand.
            }
        }
    }

    private func clearWarmUpTask() {
        warmUpTask = nil
    }

    func invalidateAll() {
        warmUpTask?.cancel()
        warmUpTask = nil
        if let idle = idleSocket {
            idleSocket = nil
            idle.task.cancel(with: .normalClosure, reason: nil)
        }
    }

    func acquire(
        proxyMode: ProxyMode,
        timeout: TimeInterval,
        forceFresh: Bool = false
    ) async throws -> (task: URLSessionWebSocketTask, mode: ProxyMode, wasReused: Bool) {
        if !forceFresh, let idle = idleSocket {
            idleSocket = nil
            let isCompatible = (proxyMode == .system) || (idle.mode == proxyMode)
            let isFresh = idle.lastUsedAt.duration(to: .now) < Self.maxIdleAge
            if isCompatible && isFresh && idle.task.state == .running {
                return (idle.task, idle.mode, true)
            }
            idle.task.cancel(with: .normalClosure, reason: nil)
        }
        let (task, activeMode) = try await connectWithHappyEyeballs(proxyMode: proxyMode, timeout: timeout)
        return (task, activeMode, false)
    }

    func release(_ task: URLSessionWebSocketTask, mode: ProxyMode) {
        guard task.state == .running else {
            task.cancel(with: .normalClosure, reason: nil)
            return
        }
        if let previous = idleSocket {
            previous.task.cancel(with: .normalClosure, reason: nil)
        }
        idleSocket = PooledSocket(task: task, mode: mode, lastUsedAt: .now)
    }

    private func shouldPreferDirect() -> Bool {
        if let until = preferDirectUntil {
            if ContinuousClock.now < until {
                return true
            }
            preferDirectUntil = nil
        }
        return false
    }

    private func recordWinningMode(_ mode: ProxyMode, requested: ProxyMode) {
        if requested == .system && mode == .direct {
            preferDirectUntil = ContinuousClock.now.advanced(by: Self.preferDirectDuration)
        } else if requested == .system && mode == .system {
            preferDirectUntil = nil
        }
    }

    private func connectWithHappyEyeballs(
        proxyMode: ProxyMode,
        timeout: TimeInterval
    ) async throws -> (URLSessionWebSocketTask, ProxyMode) {
        if proxyMode == .direct {
            let task = try await EdgeTTS.openConfiguredWebSocket(proxyMode: .direct, timeout: timeout)
            return (task, .direct)
        }

        let primaryMode: ProxyMode = shouldPreferDirect() ? .direct : .system
        let secondaryMode: ProxyMode = primaryMode == .system ? .direct : .system

        return try await withThrowingTaskGroup(of: (URLSessionWebSocketTask, ProxyMode)?.self) { group in
            // Attempt 1: primary route immediately.
            group.addTask {
                let task = try await EdgeTTS.openConfiguredWebSocket(proxyMode: primaryMode, timeout: timeout)
                return (task, primaryMode)
            }
            // Attempt 2: race secondary route after 250ms if primary hasn't finished handshake.
            group.addTask {
                try await Task.sleep(for: Self.happyEyeballsDelay)
                let task = try await EdgeTTS.openConfiguredWebSocket(proxyMode: secondaryMode, timeout: timeout)
                return (task, secondaryMode)
            }
            // Guard deadline.
            group.addTask {
                try await Task.sleep(for: .milliseconds(Int(max(500, timeout * 1000))))
                throw EdgeTTSError.timeout(timeout)
            }

            var lastError: Error = EdgeTTSError.timeout(timeout)
            var remainingAttempts = 2
            while let next = await { () -> Result<(URLSessionWebSocketTask, ProxyMode)?, Error>? in
                do {
                    guard let val = try await group.next() else { return nil }
                    return .success(val)
                } catch {
                    return .failure(error)
                }
            }() {
                switch next {
                case .success(let winner?):
                    group.cancelAll()
                    recordWinningMode(winner.1, requested: proxyMode)
                    return winner
                case .success(nil):
                    continue
                case .failure(let err):
                    if err is CancellationError { continue }
                    lastError = err
                    if case EdgeTTSError.timeout = err {
                        group.cancelAll()
                        throw err
                    }
                    remainingAttempts -= 1
                    if remainingAttempts <= 0 {
                        group.cancelAll()
                        throw lastError
                    }
                }
            }
            group.cancelAll()
            throw lastError
        }
    }
}

public enum EdgeTTS {
    private static let cacheTTL: TimeInterval = 24 * 60 * 60

    private static let pathAudioNeedle = Array("Path:audio".utf8)
    private static let contentTypeMPEGNeedle = Array("Content-Type:audio/mpeg".utf8)
    private static let turnEndMarker = "Path:turn.end"

    // Shared persistent URLSessions (DNS, TCP, TLS 1.3 session tickets stay warm).
    private static let systemSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 60
        return URLSession(configuration: cfg)
    }()

    private static let directSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 60
        cfg.connectionProxyDictionary = [:]
        return URLSession(configuration: cfg)
    }()

    private static func sharedSession(for proxyMode: ProxyMode) -> URLSession {
        proxyMode == .direct ? directSession : systemSession
    }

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

    public static func warmUp(proxyMode: ProxyMode = .system) async {
        await EdgeWebSocketPool.shared.warmUp(proxyMode: proxyMode)
    }

    public static func invalidatePool() async {
        await EdgeWebSocketPool.shared.invalidateAll()
    }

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

        let session = sharedSession(for: proxyMode)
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

    /// Streams raw MP3 payload frames immediately as they arrive over a reused or Happy-Eyeballs WebSocket.
    public static func synthesizeStream(
        text: String,
        voice: String,
        rate: String,
        volume: String,
        pitch: String,
        proxyMode: ProxyMode,
        timeout: Double,
        usePool: Bool = true
    ) -> AsyncThrowingStream<Data, Error> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return AsyncThrowingStream { $0.finish() }
        }

        let ssml = buildSSMLMessage(text: trimmed, voice: voice, rate: rate, volume: volume, pitch: pitch)
        let ttfaTimeout = VoiceConfig.clampTimeout(timeout)
        let stallTimeout = max(4.0, ttfaTimeout)

        return AsyncThrowingStream { continuation in
            let producer = Task {
                var didRetryStale = false
                var didRetrySkew = false

                while !Task.isCancelled {
                    let ws: URLSessionWebSocketTask
                    let activeMode: ProxyMode
                    let wasReused: Bool
                    do {
                        if usePool {
                            (ws, activeMode, wasReused) = try await EdgeWebSocketPool.shared.acquire(
                                proxyMode: proxyMode,
                                timeout: ttfaTimeout,
                                forceFresh: didRetryStale || didRetrySkew
                            )
                        } else {
                            ws = try await openConfiguredWebSocket(proxyMode: proxyMode, timeout: ttfaTimeout)
                            activeMode = proxyMode
                            wasReused = false
                        }
                    } catch {
                        continuation.finish(throwing: error)
                        return
                    }

                    var receivedAudio = false
                    var returnedToPool = false
                    defer {
                        if !returnedToPool {
                            ws.cancel(with: .normalClosure, reason: nil)
                        }
                    }

                    do {
                        try await ws.send(.string(ssml))

                        var turnEnded = false
                        while !turnEnded {
                            if Task.isCancelled {
                                throw CancellationError()
                            }
                            let waitSec = receivedAudio ? stallTimeout : ttfaTimeout
                            let message = try await receiveWithTimeout(ws: ws, timeout: waitSec)

                            switch message {
                            case .string(let payload):
                                if payload.contains(turnEndMarker) {
                                    turnEnded = true
                                }
                            case .data(let payload):
                                if let audioSlice = extractAudioSlice(from: payload), !audioSlice.isEmpty {
                                    receivedAudio = true
                                    continuation.yield(audioSlice)
                                }
                            @unknown default:
                                continue
                            }
                        }

                        guard receivedAudio else {
                            throw EdgeTTSError.noAudioReceived
                        }

                        if usePool {
                            await EdgeWebSocketPool.shared.release(ws, mode: activeMode)
                            returnedToPool = true
                        }
                        continuation.finish()
                        return
                    } catch is CancellationError {
                        continuation.finish(throwing: CancellationError())
                        return
                    } catch {
                        if !receivedAudio {
                            if !didRetrySkew,
                               let http = ws.response as? HTTPURLResponse,
                               http.statusCode == 403,
                               let dateHeader = http.value(forHTTPHeaderField: "Date"),
                               EdgeDRM.adjustClockSkew(serverDateHeader: dateHeader) {
                                didRetrySkew = true
                                continue
                            }
                            if wasReused && !didRetryStale {
                                didRetryStale = true
                                continue
                            }
                        }
                        continuation.finish(throwing: error)
                        return
                    }
                }
                continuation.finish(throwing: CancellationError())
            }

            continuation.onTermination = { _ in
                producer.cancel()
            }
        }
    }

    /// Convenience helper collecting the streamed MP3 bytes into one `Data` buffer.
    public static func synthesizeChunk(
        text: String,
        voice: String,
        rate: String,
        volume: String,
        pitch: String,
        proxyMode: ProxyMode,
        timeout: Double
    ) async throws -> Data {
        var collected = Data()
        for try await slice in synthesizeStream(
            text: text,
            voice: voice,
            rate: rate,
            volume: volume,
            pitch: pitch,
            proxyMode: proxyMode,
            timeout: timeout
        ) {
            collected.append(slice)
        }
        return collected
    }

    fileprivate static func openConfiguredWebSocket(
        proxyMode: ProxyMode,
        timeout: TimeInterval
    ) async throws -> URLSessionWebSocketTask {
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

        let session = sharedSession(for: proxyMode)
        let wsTask = session.webSocketTask(with: request)
        wsTask.resume()

        let timestamp = EdgeDRM.jsUTCDateString()
        let speechConfigMsg =
            "X-Timestamp:\(timestamp)\r\n" +
            "Content-Type:application/json; charset=utf-8\r\n" +
            "Path:speech.config\r\n\r\n" +
            #"{"context":{"synthesis":{"audio":{"metadataoptions":{"sentenceBoundaryEnabled":"true","wordBoundaryEnabled":"false"},"outputFormat":"audio-24khz-48kbitrate-mono-mp3"}}}}"# +
            "\r\n"

        do {
            try await sendWithTimeout(ws: wsTask, message: .string(speechConfigMsg), timeout: timeout)
            return wsTask
        } catch {
            wsTask.cancel(with: .normalClosure, reason: nil)
            throw error
        }
    }

    private static func sendWithTimeout(
        ws: URLSessionWebSocketTask,
        message: URLSessionWebSocketTask.Message,
        timeout: TimeInterval
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await ws.send(message)
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(Int(max(500, timeout * 1000))))
                throw EdgeTTSError.timeout(timeout)
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    private static func receiveWithTimeout(
        ws: URLSessionWebSocketTask,
        timeout: TimeInterval
    ) async throws -> URLSessionWebSocketTask.Message {
        try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
            group.addTask {
                try await ws.receive()
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(Int(max(500, timeout * 1000))))
                throw EdgeTTSError.timeout(timeout)
            }
            guard let msg = try await group.next() else {
                throw EdgeTTSError.noAudioReceived
            }
            group.cancelAll()
            return msg
        }
    }

    /// Zero-copy header inspection directly on raw binary frame bytes.
    @inline(__always)
    static func extractAudioSlice(from payload: Data) -> Data? {
        guard payload.count >= 2 else { return nil }
        let start = payload.startIndex
        let headerLength = (Int(payload[start]) << 8) | Int(payload[start + 1])
        let dataOffset = 2 + headerLength
        guard dataOffset < payload.count else { return nil }

        let isAudioMPEG = payload.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            let hdrPtr = base.advanced(by: 2)
            let hdrLen = headerLength
            let hasPathAudio = memmem(hdrPtr, hdrLen, pathAudioNeedle, pathAudioNeedle.count) != nil
            guard hasPathAudio else { return false }
            return memmem(hdrPtr, hdrLen, contentTypeMPEGNeedle, contentTypeMPEGNeedle.count) != nil
        }
        guard isAudioMPEG else { return nil }
        return payload[(start + dataOffset)..<payload.endIndex]
    }

    private static func buildSSMLMessage(
        text: String,
        voice: String,
        rate: String,
        volume: String,
        pitch: String
    ) -> String {
        let timestamp = EdgeDRM.jsUTCDateString()
        let escaped = xmlEscape(removeIncompatibleChars(text))
        let ssml =
            "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='en-US'>" +
            "<voice name='\(xmlEscape(voice))'>" +
            "<prosody pitch='\(pitch)' rate='\(rate)' volume='\(volume)'>" +
            "\(escaped)" +
            "</prosody></voice></speak>"
        let requestId = EdgeDRM.generateConnectID()
        return "X-RequestId:\(requestId)\r\n" +
            "Content-Type:application/ssml+xml\r\n" +
            "X-Timestamp:\(timestamp)Z\r\n" +
            "Path:ssml\r\n\r\n" +
            ssml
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
