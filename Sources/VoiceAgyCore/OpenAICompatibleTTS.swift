import Foundation

public struct HTTPTTSPreset: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let baseURL: String
    public let model: String
    public let voice: String
    public let format: String

    public init(
        id: String,
        name: String,
        baseURL: String,
        model: String,
        voice: String,
        format: String
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.model = model
        self.voice = voice
        self.format = format
    }
}

public enum OpenAICompatibleTTSError: LocalizedError, Equatable, Sendable {
    case invalidURL(String)
    case timeout(Double)
    case httpError(Int, String?)
    case emptyAudio

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let raw):
            return "HTTP TTS 地址无效: \(raw)"
        case .timeout(let sec):
            return "HTTP TTS 请求超时（\(String(format: "%.1f", sec))s）"
        case .httpError(let code, let detail):
            return "HTTP TTS 错误 \(code)\(detail.map { ": \($0)" } ?? "")"
        case .emptyAudio:
            return "HTTP TTS 返回了空音频"
        }
    }
}

public enum OpenAICompatibleTTS {
    public static let presets: [HTTPTTSPreset] = [
        HTTPTTSPreset(
            id: "mlx-audio",
            name: "mlx-audio",
            baseURL: "http://127.0.0.1:8000/v1/audio/speech",
            model: "mlx-community/Kokoro-82M-bf16",
            voice: "zf_xiaoxiao",
            format: "wav"
        ),
        HTTPTTSPreset(
            id: "kokoro-fastapi",
            name: "kokoro-fastapi",
            baseURL: "http://127.0.0.1:8880/v1/audio/speech",
            model: "kokoro",
            voice: "zf_xiaoxiao",
            format: "mp3"
        ),
        HTTPTTSPreset(
            id: "openai",
            name: "OpenAI TTS",
            baseURL: "https://api.openai.com/v1/audio/speech",
            model: "gpt-4o-mini-tts",
            voice: "alloy",
            format: "mp3"
        ),
    ]

    public static func resolveSpeechURL(from rawBaseURL: String) -> URL? {
        let trimmed = rawBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return nil }

        let target: String
        let lower = trimmed.lowercased()
        if lower.hasSuffix("/audio/speech") {
            target = trimmed
        } else if lower.hasSuffix("/v1") {
            target = "\(trimmed)/audio/speech"
        } else {
            target = "\(trimmed)/v1/audio/speech"
        }

        guard let url = URL(string: target),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return nil
        }
        return url
    }

    public static func speedMultiplier(fromRatePercent rate: String) -> Double {
        let pct = ProsodyParser.parsePercent(rate, fallback: 0.0)
        let raw = 1.0 + pct / 100.0
        let clamped = min(4.0, max(0.25, raw))
        return (clamped * 100.0).rounded() / 100.0
    }

    private struct SpeechRequestBody: Encodable {
        let model: String
        let input: String
        let voice: String
        let response_format: String
        let speed: Double
    }

    public static func synthesizeChunk(
        text: String,
        baseURL: String,
        model: String,
        voice: String,
        responseFormat: String = VoiceConfig.defaultHTTPTTSFormat,
        rate: String = "+0%",
        proxyMode: ProxyMode = .system,
        timeout: Double = VoiceConfig.defaultSynthTimeout,
        apiKey: String? = nil,
        session: URLSession? = nil
    ) async throws -> Data {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Data() }

        guard let url = resolveSpeechURL(from: baseURL) else {
            throw OpenAICompatibleTTSError.invalidURL(baseURL)
        }

        let effectiveTimeout = VoiceConfig.clampTimeout(timeout)
        let modelName = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let voiceName = voice.trimmingCharacters(in: .whitespacesAndNewlines)
        let format = VoiceConfig.normalizeHTTPTTSFormat(responseFormat)
        let payload = SpeechRequestBody(
            model: modelName.isEmpty ? VoiceConfig.defaultHTTPTTSModel : modelName,
            input: trimmed,
            voice: voiceName.isEmpty ? VoiceConfig.defaultHTTPTTSVoice : voiceName,
            response_format: format,
            speed: speedMultiplier(fromRatePercent: rate)
        )

        var req = URLRequest(url: url, timeoutInterval: effectiveTimeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let resolvedKey = (apiKey ?? KeychainStore.read(.httpTTSAPIKey))?.trimmingCharacters(in: .whitespacesAndNewlines),
           !resolvedKey.isEmpty {
            req.setValue("Bearer \(resolvedKey)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONEncoder().encode(payload)

        let activeSession: URLSession
        let ownsSession: Bool
        if let session {
            activeSession = session
            ownsSession = false
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = effectiveTimeout
            cfg.timeoutIntervalForResource = effectiveTimeout
            if SpeechSummarizer.isLocalhostHost(url.host) || proxyMode == .direct {
                cfg.connectionProxyDictionary = [:]
            }
            activeSession = URLSession(configuration: cfg)
            ownsSession = true
        }
        defer {
            if ownsSession {
                activeSession.finishTasksAndInvalidate()
            }
        }

        let (data, response) = try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            group.addTask {
                try await activeSession.data(for: req)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(effectiveTimeout * 1_000_000_000))
                throw OpenAICompatibleTTSError.timeout(effectiveTimeout)
            }
            guard let result = try await group.next() else {
                throw OpenAICompatibleTTSError.emptyAudio
            }
            group.cancelAll()
            return result
        }

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let rawDetail = String(data: data.prefix(256), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = rawDetail.flatMap { $0.isEmpty ? nil : String($0.prefix(160)) }
            throw OpenAICompatibleTTSError.httpError(http.statusCode, detail)
        }

        guard !data.isEmpty else {
            throw OpenAICompatibleTTSError.emptyAudio
        }
        return data
    }

    public static func testConnection(
        config: VoiceConfig,
        apiKey: String? = nil,
        session: URLSession? = nil
    ) async -> Result<(latencyMs: Int, byteCount: Int), Error> {
        let start = Date()
        do {
            let audio = try await synthesizeChunk(
                text: "测试",
                baseURL: config.httpTTSBaseURL,
                model: config.httpTTSModel,
                voice: config.httpTTSVoice,
                responseFormat: config.httpTTSFormat,
                rate: config.rate,
                proxyMode: config.proxyMode,
                timeout: min(config.synthTimeout, 6.0),
                apiKey: apiKey,
                session: session
            )
            let elapsedMs = max(1, Int((Date().timeIntervalSince(start) * 1000.0).rounded()))
            return .success((latencyMs: elapsedMs, byteCount: audio.count))
        } catch {
            return .failure(error)
        }
    }
}
