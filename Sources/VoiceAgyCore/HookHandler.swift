import Foundation

public struct HookSpeechPayload: Equatable, Sendable {
    public let cleanedText: String
    public let rawText: String
    public let title: String
    public let source: String?
    public let eventKind: SpeechEventKind
    public let hasExplicitSpokenTag: Bool

    public init(
        cleanedText: String,
        rawText: String,
        title: String,
        source: String? = nil,
        eventKind: SpeechEventKind,
        hasExplicitSpokenTag: Bool = false
    ) {
        self.cleanedText = cleanedText
        self.rawText = rawText
        self.title = title
        self.source = source
        self.eventKind = eventKind
        self.hasExplicitSpokenTag = hasExplicitSpokenTag
    }
}

public enum HookEventAction: Equatable, Sendable {
    case none
    case stop
    case speak(HookSpeechPayload)
}

public enum HookAction: Equatable, Sendable {
    case none
    case stop
    case speak(String)
}

public enum HookHandler {
    private static let limitReasons: Set<String> = [
        "MAX_INVOCATIONS",
        "MAX_FORCED_INVOCATIONS",
        "MAX_TOKEN_BUDGET_EXCEEDED",
    ]

    public static func handlePayload(_ data: Data, config: VoiceConfig) -> HookAction {
        switch handleEvent(data, config: config) {
        case .none:
            return .none
        case .stop:
            return .stop
        case .speak(let payload):
            return .speak(payload.cleanedText)
        }
    }

    public static func handleEvent(_ data: Data, config: VoiceConfig) -> HookEventAction {
        guard !data.isEmpty,
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .none
        }

        let event = (payload["hookEventName"] as? String) ?? ""
        let source = extractSourceName(from: payload)

        switch event {
        case "PreInvocation":
            guard config.interruptOnNewTurn else { return .none }
            let invocationNum = (payload["invocationNum"] as? Int) ?? 0
            return invocationNum == 0 ? .stop : .none

        case "PreToolUse":
            guard config.enabled, config.notifyOnQuestion else { return .none }
            guard let toolCall = payload["toolCall"] as? [String: Any],
                  (toolCall["name"] as? String) == "ask_question" else {
                return .none
            }
            if let args = toolCall["args"] as? [String: Any],
               let questions = args["questions"] as? [[String: Any]],
               let firstQuestion = questions.first?["question"] as? String {
                let cleaned = TextCleaner.cleanMarkdownForSpeech(
                    firstQuestion,
                    mode: .summary,
                    maxChars: 80,
                    skipCodeOnly: true,
                    truncationSuffix: ""
                )
                if !cleaned.isEmpty {
                    let message = "需要你确认：\(cleaned)"
                    return .speak(HookSpeechPayload(
                        cleanedText: message,
                        rawText: firstQuestion,
                        title: "需要你确认",
                        source: source,
                        eventKind: .question
                    ))
                }
            }
            let fallback = "有个问题需要你确认。"
            return .speak(HookSpeechPayload(
                cleanedText: fallback,
                rawText: fallback,
                title: "需要你确认",
                source: source,
                eventKind: .question
            ))

        case "Stop":
            guard config.enabled else { return .none }
            let reason = (payload["terminationReason"] as? String) ?? ""
            if reason == "NO_TOOL_CALL" {
                guard config.notifyOnReply else { return .none }
                guard let transcriptPath = payload["transcriptPath"] as? String,
                      !transcriptPath.isEmpty else {
                    return .none
                }
                let reply = TranscriptReader.extractLatestReply(from: transcriptPath)
                guard !reply.isEmpty else { return .none }
                if config.preferSpokenTag, let explicitSpoken = TextCleaner.extractSpokenTag(from: reply) {
                    return .speak(HookSpeechPayload(
                        cleanedText: explicitSpoken,
                        rawText: reply,
                        title: "回复完成",
                        source: source,
                        eventKind: .reply,
                        hasExplicitSpokenTag: true
                    ))
                }
                let spoken = TextCleaner.cleanMarkdownForSpeech(reply, config: config)
                guard !spoken.isEmpty else { return .none }
                return .speak(HookSpeechPayload(
                    cleanedText: spoken,
                    rawText: reply,
                    title: "回复完成",
                    source: source,
                    eventKind: .reply,
                    hasExplicitSpokenTag: false
                ))
            }
            if reason == "ERROR" {
                guard config.notifyOnError else { return .none }
                let message = "任务执行出错，请看一下。"
                return .speak(HookSpeechPayload(
                    cleanedText: message,
                    rawText: message,
                    title: "任务出错",
                    source: source,
                    eventKind: .error
                ))
            }
            if limitReasons.contains(reason) {
                guard config.notifyOnError else { return .none }
                let message = "任务已达到上限，请看一下。"
                return .speak(HookSpeechPayload(
                    cleanedText: message,
                    rawText: message,
                    title: "任务达上限",
                    source: source,
                    eventKind: .limit
                ))
            }
            return .none

        default:
            return .none
        }
    }

    public static func extractSourceName(from payload: [String: Any]) -> String? {
        if let roots = payload["workspaceRoots"] as? [String],
           let first = roots.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            let name = lastPathComponent(of: first)
            if !name.isEmpty { return name }
        }
        for key in ["cwd", "workspaceRoot"] {
            if let path = payload[key] as? String {
                let name = lastPathComponent(of: path)
                if !name.isEmpty { return name }
            }
        }
        if let projectName = payload["projectName"] as? String {
            let trimmed = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let conversationID = payload["conversationId"] as? String {
            let trimmed = conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return "会话 \(trimmed.prefix(6))"
            }
        }
        return nil
    }

    private static func lastPathComponent(of rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let name = URL(fileURLWithPath: trimmed).lastPathComponent
        return name == "/" ? "" : name
    }
}
