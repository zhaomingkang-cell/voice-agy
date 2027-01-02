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

public enum SummaryStreamEvent: Equatable, Sendable {
    case sentence(String)
    case completed(SummaryResult)
}

public enum SpeechSummarizer {
    private static let thinkingTagRegex = try! NSRegularExpression(
        pattern: #"(?is)<think>[\s\S]*?</think>"#
    )

    // Persistent Keep-Alive URLSessions (avoids per-request TCP/TLS handshakes for local & remote LLMs).
    private static let directSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 2
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        cfg.connectionProxyDictionary = [:]
        return URLSession(configuration: cfg)
    }()

    private static let systemSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 2
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        return URLSession(configuration: cfg)
    }()

    private static func resolveSession(for url: URL, proxyMode: ProxyMode, injected: URLSession?) -> URLSession {
        if let injected { return injected }
        if isLocalhostHost(url.host) || proxyMode == .direct {
            return directSession
        }
        return systemSession
    }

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

    /// Clean-first preprocessing: strips code blocks, tables, URLs and paths in ~40µs BEFORE LLM tokenization,
    /// and preserves BOTH the opening and trailing conclusion sections when replies exceed 3,500 characters.
    public static func prepareInputForSummarizer(_ rawText: String, maxChars: Int = 3500) -> String {
        let cleaned = TextCleaner.cleanMarkdownForSpeech(
            rawText,
            mode: .full,
            maxChars: 0,
            skipCodeOnly: false,
            truncationSuffix: "",
            preferSpokenTag: false
        )
        let source = cleaned.isEmpty ? rawText : cleaned
        guard source.count > maxChars, maxChars > 200 else {
            return source
        }
        let headCount = min(1500, maxChars / 2)
        let tailCount = maxChars - headCount
        return "\(source.prefix(headCount))\n…\n\(source.suffix(tailCount))"
    }

    public static func summarize(
        rawText: String,
        fallbackCleanedText: String,
        config: VoiceConfig,
        apiKey: String? = nil,
        session: URLSession? = nil
    ) async -> SummaryResult {
        var finalResult: SummaryResult?
        for await event in summarizeStream(
            rawText: rawText,
            fallbackCleanedText: fallbackCleanedText,
            config: config,
            apiKey: apiKey,
            session: session
        ) {
            if case .completed(let result) = event {
                finalResult = result
            }
        }
        return finalResult ?? SummaryResult(text: fallbackCleanedText, tier: .heuristic)
    }

    /// Streams completed spoken sentences immediately while the LLM is still generating,
    /// filtering `<think>...</think>` blocks incrementally across SSE chunk boundaries.
    public static func summarizeStream(
        rawText: String,
        fallbackCleanedText: String,
        config: VoiceConfig,
        apiKey: String? = nil,
        session: URLSession? = nil
    ) -> AsyncStream<SummaryStreamEvent> {
        AsyncStream { continuation in
            let task = Task {
                // Tier 1: explicit <spoken> tag always wins
                if config.preferSpokenTag, let spoken = TextCleaner.extractSpokenTag(from: rawText) {
                    continuation.yield(.sentence(spoken))
                    continuation.yield(.completed(SummaryResult(text: spoken, tier: .spokenTag)))
                    continuation.finish()
                    return
                }

                // Bypass LLM overhead for already short plain replies
                if fallbackCleanedText.count <= 45 && !fallbackCleanedText.isEmpty && !rawText.contains("```") {
                    continuation.yield(.sentence(fallbackCleanedText))
                    continuation.yield(.completed(SummaryResult(text: fallbackCleanedText, tier: .heuristic)))
                    continuation.finish()
                    return
                }

                let timeout = VoiceConfig.clampSummaryTimeout(config.summaryTimeout)
                let preparedInput = prepareInputForSummarizer(rawText)
                var lastNote: String?

                // Tier 2a: Apple FoundationModels (on-device)
                if config.summaryProvider == .auto || config.summaryProvider == .appleFM {
                    if isAppleFMAvailable() {
                        do {
                            if let summary = try await summarizeWithAppleFM(
                                preparedInput: preparedInput,
                                timeout: timeout,
                                onSentence: { continuation.yield(.sentence($0)) }
                            ) {
                                continuation.yield(.completed(SummaryResult(text: summary, tier: .appleFM)))
                                continuation.finish()
                                return
                            }
                        } catch {
                            lastNote = "Apple 端侧摘要失败: \(error.localizedDescription)"
                            VoicePaths.logError(lastNote ?? "")
                        }
                    } else if config.summaryProvider == .appleFM {
                        lastNote = "Apple 端侧模型不可用: \(appleFMAvailabilityDescription())"
                    }
                }

                // Tier 2b: OpenAI-compatible /v1/chat/completions (SSE streaming with non-streaming JSON fallback)
                if config.summaryProvider == .auto || config.summaryProvider == .openaiCompat {
                    if let url = resolveChatCompletionsURL(from: config.summaryBaseURL) {
                        do {
                            if let summary = try await summarizeWithOpenAICompatStream(
                                preparedInput: preparedInput,
                                url: url,
                                model: config.summaryModel,
                                timeout: timeout,
                                proxyMode: config.proxyMode,
                                apiKey: apiKey ?? KeychainStore.read(.summaryLLMAPIKey),
                                injectedSession: session,
                                onSentence: { continuation.yield(.sentence($0)) }
                            ) {
                                continuation.yield(.completed(SummaryResult(text: summary, tier: .openaiCompat)))
                                continuation.finish()
                                return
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
                if !finalText.isEmpty {
                    continuation.yield(.sentence(finalText))
                }
                continuation.yield(.completed(SummaryResult(text: finalText, tier: .heuristic, fallbackNote: lastNote)))
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private static func summarizeWithAppleFM(
        preparedInput: String,
        timeout: Double,
        onSentence: @escaping @Sendable (String) -> Void
    ) async throws -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let output = try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    let fmSession = LanguageModelSession(instructions: systemPrompt)
                    let response = try await fmSession.respond(to: preparedInput)
                    return response.content
                }
                group.addTask {
                    try await Task.sleep(for: .milliseconds(Int(max(1500, timeout * 1000))))
                    throw URLError(.timedOut)
                }
                guard let result = try await group.next() else {
                    throw URLError(.cannotParseResponse)
                }
                group.cancelAll()
                return result
            }
            let cleaned = cleanLLMOutput(output)
            guard !cleaned.isEmpty else { return nil }
            onSentence(cleaned)
            return cleaned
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
        let stream: Bool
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

    private struct ChatStreamChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                let content: String?
            }
            let delta: Delta
        }
        let choices: [Choice]
    }

    /// Stateful incremental filter that removes `<think>...</think>` across arbitrary token boundaries
    /// and emits complete spoken sentences as soon as sentence punctuation arrives.
    private struct StreamingSentenceFilter {
        private var rawPending = ""
        private var inThink = false
        private var sentencePending = ""
        private(set) var fullVisible = ""

        private static let openTag = "<think>"
        private static let closeTag = "</think>"
        private static let terminators: Set<Character> = ["。", "！", "？", "!", "?", "\n"]

        mutating func push(_ delta: String) -> [String] {
            rawPending.append(delta)
            var visibleDelta = ""

            while !rawPending.isEmpty {
                let lower = rawPending.lowercased()
                if inThink {
                    if let range = lower.range(of: Self.closeTag) {
                        let offset = lower.distance(from: lower.startIndex, to: range.upperBound)
                        rawPending.removeFirst(offset)
                        inThink = false
                    } else {
                        // Keep only a possible partial prefix of `</think>`.
                        let keep = max(0, min(rawPending.count, Self.closeTag.count - 1))
                        rawPending = String(rawPending.suffix(keep))
                        break
                    }
                } else {
                    if let range = lower.range(of: Self.openTag) {
                        let startOffset = lower.distance(from: lower.startIndex, to: range.lowerBound)
                        let endOffset = lower.distance(from: lower.startIndex, to: range.upperBound)
                        let before = rawPending.prefix(startOffset)
                        visibleDelta.append(contentsOf: before)
                        rawPending.removeFirst(endOffset)
                        inThink = true
                    } else if let ltIndex = rawPending.lastIndex(of: "<") {
                        let tail = lower[ltIndex...]
                        if Self.openTag.hasPrefix(tail) {
                            visibleDelta.append(contentsOf: rawPending[..<ltIndex])
                            rawPending = String(rawPending[ltIndex...])
                            break
                        } else {
                            visibleDelta.append(rawPending)
                            rawPending.removeAll(keepingCapacity: true)
                        }
                    } else {
                        visibleDelta.append(rawPending)
                        rawPending.removeAll(keepingCapacity: true)
                    }
                }
            }

            guard !visibleDelta.isEmpty else { return [] }
            sentencePending.append(visibleDelta)

            var emitted: [String] = []
            while let idx = sentencePending.firstIndex(where: { Self.terminators.contains($0) }) {
                let countUpToEnd = sentencePending.distance(from: sentencePending.startIndex, to: idx) + 1
                if countUpToEnd < 10 && sentencePending[idx] == "\n" {
                    let prefix = String(sentencePending[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
                    sentencePending.removeSubrange(...idx)
                    if !prefix.isEmpty {
                        sentencePending = prefix + " " + sentencePending
                    }
                    continue
                }
                let rawSentence = String(sentencePending[...idx])
                sentencePending.removeSubrange(...idx)
                let cleaned = SpeechSummarizer.cleanLLMOutput(rawSentence)
                if !cleaned.isEmpty {
                    emitted.append(cleaned)
                    fullVisible = fullVisible.isEmpty ? cleaned : "\(fullVisible) \(cleaned)"
                }
            }
            return emitted
        }

        mutating func finish() -> [String] {
            var emitted: [String] = []
            if !inThink && !rawPending.isEmpty {
                sentencePending.append(rawPending)
                rawPending.removeAll(keepingCapacity: true)
            }
            let tail = SpeechSummarizer.cleanLLMOutput(sentencePending)
            sentencePending.removeAll(keepingCapacity: true)
            if !tail.isEmpty {
                emitted.append(tail)
                fullVisible = fullVisible.isEmpty ? tail : "\(fullVisible) \(tail)"
            }
            return emitted
        }
    }

    private static func summarizeWithOpenAICompatStream(
        preparedInput: String,
        url: URL,
        model: String,
        timeout: Double,
        proxyMode: ProxyMode,
        apiKey: String?,
        injectedSession: URLSession?,
        onSentence: @escaping @Sendable (String) -> Void
    ) async throws -> String? {
        let modelName = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = ChatRequestBody(
            model: modelName.isEmpty ? "default" : modelName,
            temperature: 0.2,
            max_tokens: 140,
            stream: true,
            messages: [
                .init(role: "system", content: systemPrompt),
                .init(role: "user", content: preparedInput),
            ]
        )

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONEncoder().encode(body)

        let session = resolveSession(for: url, proxyMode: proxyMode, injected: injectedSession)
        let (bytes, response) = try await session.bytes(for: req)

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(
                domain: "VoiceAgySummarizer",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
            )
        }

        let contentType = (response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Type")?
            .lowercased() ?? ""

        // Transparently handle SSE streaming responses vs standard JSON responses.
        var sawSSE = contentType.contains("text/event-stream")
        var rawLines: [String] = []
        var filter = StreamingSentenceFilter()

        for try await line in bytes.lines {
            if Task.isCancelled { throw CancellationError() }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            if trimmed.hasPrefix("data:") {
                sawSSE = true
                let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                if let data = payload.data(using: .utf8),
                   let chunk = try? JSONDecoder().decode(ChatStreamChunk.self, from: data),
                   let delta = chunk.choices.first?.delta.content,
                   !delta.isEmpty {
                    for sentence in filter.push(delta) {
                        onSentence(sentence)
                    }
                }
            } else if !sawSSE {
                rawLines.append(line)
            }
        }

        if sawSSE {
            for sentence in filter.finish() {
                onSentence(sentence)
            }
            let result = filter.fullVisible.trimmingCharacters(in: .whitespacesAndNewlines)
            return result.isEmpty ? nil : result
        }

        // Standard non-streaming JSON fallback
        let fullJSON = rawLines.joined(separator: "\n")
        guard let jsonData = fullJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(ChatResponseBody.self, from: jsonData),
              let content = decoded.choices.first?.message.content else {
            return nil
        }
        let cleaned = cleanLLMOutput(content)
        guard !cleaned.isEmpty else { return nil }
        onSentence(cleaned)
        return cleaned
    }

    static func cleanLLMOutput(_ raw: String) -> String {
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
