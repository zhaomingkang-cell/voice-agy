import Foundation

#if canImport(FoundationModels)
import FoundationModels
#endif

public enum SummaryTier: String, Equatable, Sendable {
    case spokenTag = "spoken-tag"
    case appleFM = "apple-fm"
    case openaiCompat = "openai-compat"
    case heuristic = "heuristic"
}

public struct SummaryResult: Equatable, Sendable {
    public let text: String
    public let tier: SummaryTier
    public let fallbackNote: String?

    public init(text: String, tier: SummaryTier, fallbackNote: String? = nil) {
        self.text = text
        self.tier = tier
        self.fallbackNote = fallbackNote
    }
}

public enum SpeechSummarizer {
    private static let thinkingTagRegex = try! NSRegularExpression(
        pattern: #"(?is)<think>[\s\S]*?</think>"#
    )

    public static let systemPrompt = """
    你是语音播报助手。请将下面这段 AI 回复提炼成 1 到 2 句自然流畅的中文口语汇报（不超过 90 字），直接说核心结论、已完成动作或需要用户确认的事项。禁止输出 Markdown、代码块、文件路径、网址、列表符号或思考过程。
    """

    public static func isAppleFMAvailable() -> Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability {
                return true
            }
        }
        #endif
        return false
    }

    public static func appleFMAvailabilityDescription() -> String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return "可用"
            case .unavailable(let reason):
                return "不可用（\(String(describing: reason))）"
            }
        }
        return "需要 macOS 26+"
        #else
        return "当前 SDK 不支持"
        #endif
    }

    public static func isLocalhostHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return false }
        return host == "127.0.0.1"
            || host == "localhost"
            || host == "::1"
            || host == "[::1]"
            || host.hasSuffix(".local")
    }

    public static func resolveChatCompletionsURL(from rawBaseURL: String) -> URL? {
        let trimmed = rawBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return nil }

        let target: String
        let lower = trimmed.lowercased()
        if lower.hasSuffix("/chat/completions") {
            target = trimmed
        } else if lower.hasSuffix("/v1") {
            target = "\(trimmed)/chat/completions"
        } else {
            target = "\(trimmed)/v1/chat/completions"
        }
        guard let url = URL(string: target),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return nil
        }
        return url
    }

    public static func stripThinkingTags(_ text: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        var cleaned = thinkingTagRegex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("\"") && cleaned.hasSuffix("\"") && cleaned.count >= 2 {
            cleaned.removeFirst()
            cleaned.removeLast()
        }
        if cleaned.hasPrefix("“") && cleaned.hasSuffix("”") && cleaned.count >= 2 {
            cleaned.removeFirst()
            cleaned.removeLast()
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func summarize(
        rawText: String,
        fallbackCleanedText: String,
        config: VoiceConfig,
        apiKey: String? = nil,
        session: URLSession? = nil
    ) async -> SummaryResult {
        // Tier 1: explicit <spoken> tag always wins
        if config.preferSpokenTag, let spoken = TextCleaner.extractSpokenTag(from: rawText) {
            return SummaryResult(text: spoken, tier: .spokenTag, fallbackNote: nil)
        }

        // Bypass LLM overhead for already short plain replies
        if fallbackCleanedText.count <= 45 && !fallbackCleanedText.isEmpty && !rawText.contains("```") {
            return SummaryResult(text: fallbackCleanedText, tier: .heuristic, fallbackNote: nil)
        }

        let timeout = VoiceConfig.clampSummaryTimeout(config.summaryTimeout)
        var lastNote: String?

        // Tier 2a: Apple FoundationModels (on-device)
        if config.summaryProvider == .auto || config.summaryProvider == .appleFM {
            if isAppleFMAvailable() {
                do {
                    if let summary = try await summarizeWithAppleFM(rawText: rawText, timeout: timeout) {
                        return SummaryResult(text: summary, tier: .appleFM, fallbackNote: nil)
                    }
                } catch {
                    lastNote = "Apple 端侧摘要失败: \(error.localizedDescription)"
                    VoicePaths.logError(lastNote ?? "")
                }
            } else if config.summaryProvider == .appleFM {
                lastNote = "Apple 端侧模型不可用: \(appleFMAvailabilityDescription())"
            }
        }

        // Tier 2b: OpenAI-compatible /v1/chat/completions
        if config.summaryProvider == .auto || config.summaryProvider == .openaiCompat {
            if let url = resolveChatCompletionsURL(from: config.summaryBaseURL) {
                do {
                    if let summary = try await summarizeWithOpenAICompat(
                        rawText: rawText,
                        url: url,
                        model: config.summaryModel,
                        timeout: timeout,
                        proxyMode: config.proxyMode,
                        apiKey: apiKey ?? KeychainStore.read(.summaryLLMAPIKey),
                        injectedSession: session
                    ) {
                        return SummaryResult(text: summary, tier: .openaiCompat, fallbackNote: nil)
                    }
                } catch {
                    lastNote = "兼容 LLM 摘要失败: \(error.localizedDescription)"
                    VoicePaths.logError(lastNote ?? "")
                }
            } else if config.summaryProvider == .openaiCompat {
                lastNote = "未配置有效的兼容 LLM 地址"
            }
        }

        // Tier 3: Heuristic conclusion-first fallback
        let heuristic = TextCleaner.extractHeuristicSummary(
            rawText,
            maxChars: config.maxChars,
            suffix: config.truncationSuffix
        )
        let finalText = heuristic.isEmpty ? fallbackCleanedText : heuristic
        return SummaryResult(text: finalText, tier: .heuristic, fallbackNote: lastNote)
    }

    private static func summarizeWithAppleFM(rawText: String, timeout: Double) async throws -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let boundedInput = String(rawText.prefix(3500))
            let output = try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    let session = LanguageModelSession(instructions: systemPrompt)
                    let response = try await session.respond(to: boundedInput)
                    return response.content
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(max(1.5, timeout) * 1_000_000_000))
                    throw URLError(.timedOut)
                }
                guard let result = try await group.next() else {
                    throw URLError(.cannotParseResponse)
                }
                group.cancelAll()
                return result
            }
            let cleaned = cleanLLMOutput(output)
            return cleaned.isEmpty ? nil : cleaned
        }
        #endif
        return nil
    }

    private struct ChatRequestBody: Encodable {
        struct Message: Encodable {
            let role: String
            let content: String
        }
        let model: String
        let temperature: Double
        let max_tokens: Int
        let messages: [Message]
    }

    private struct ChatResponseBody: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
            }
            let message: Message
        }
        let choices: [Choice]
    }

    private static func summarizeWithOpenAICompat(
        rawText: String,
        url: URL,
        model: String,
        timeout: Double,
        proxyMode: ProxyMode,
        apiKey: String?,
        injectedSession: URLSession?
    ) async throws -> String? {
        let modelName = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let boundedInput = String(rawText.prefix(3500))
        let body = ChatRequestBody(
            model: modelName.isEmpty ? "default" : modelName,
            temperature: 0.2,
            max_tokens: 140,
            messages: [
                .init(role: "system", content: systemPrompt),
                .init(role: "user", content: boundedInput),
            ]
        )

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONEncoder().encode(body)

        let session: URLSession
        let ownsSession: Bool
        if let injectedSession {
            session = injectedSession
            ownsSession = false
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = timeout
            cfg.timeoutIntervalForResource = timeout
            if isLocalhostHost(url.host) || proxyMode == .direct {
                cfg.connectionProxyDictionary = [:]
            }
            session = URLSession(configuration: cfg)
            ownsSession = true
        }
        defer {
            if ownsSession {
                session.finishTasksAndInvalidate()
            }
        }

        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(
                domain: "VoiceAgySummarizer",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
            )
        }

        let decoded = try JSONDecoder().decode(ChatResponseBody.self, from: data)
        guard let content = decoded.choices.first?.message.content else {
            return nil
        }
        let cleaned = cleanLLMOutput(content)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func cleanLLMOutput(_ raw: String) -> String {
        let stripped = stripThinkingTags(raw)
        return TextCleaner.cleanMarkdownForSpeech(
            stripped,
            mode: .full,
            maxChars: 0,
            skipCodeOnly: true,
            truncationSuffix: "",
            preferSpokenTag: false
        )
    }
}
