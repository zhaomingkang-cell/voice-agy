import Foundation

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
        guard !data.isEmpty,
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .none
        }

        let event = (payload["hookEventName"] as? String) ?? ""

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
                    return .speak("需要你确认：\(cleaned)")
                }
            }
            return .speak("有个问题需要你确认。")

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
                let spoken = TextCleaner.cleanMarkdownForSpeech(reply, config: config)
                return spoken.isEmpty ? .none : .speak(spoken)
            }
            if reason == "ERROR" {
                return config.notifyOnError ? .speak("任务执行出错，请看一下。") : .none
            }
            if limitReasons.contains(reason) {
                return config.notifyOnError ? .speak("任务已达到上限，请看一下。") : .none
            }
            return .none

        default:
            return .none
        }
    }
}
