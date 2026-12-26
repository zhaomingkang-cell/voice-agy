import Foundation
import Testing
@testable import VoiceAgyCore

@Suite("VoiceAgyCore Tests")
struct VoiceAgyCoreTests {
    // MARK: - EdgeDRM

    @Test("EdgeDRM v2 golden vectors match Python edge-tts")
    func edgeDRMV2GoldenVectors() {
        EdgeDRM.resetClockSkewForTesting()
        #expect(
            EdgeDRM.generateSecMsGEC(unixTimestamp: 1_700_000_000.0)
                == "2CD23A2CA0B2595A-F3C846C370E05F9CC83ACC5F995C5F5D87A4D0F14CE8936A0F902E64099E38A2"
        )
        #expect(
            EdgeDRM.generateSecMsGEC(unixTimestamp: 1_760_000_000.0)
                == "6D50DDDB91812C33-DD68EFB01898B0750C9797D51A5FF93471DFDAE6888A1039D532CBDCCE54545D"
        )
    }

    @Test("EdgeDRM HTTP date parsing and clock skew adjustment")
    func edgeDRMClockSkewAdjustment() {
        EdgeDRM.resetClockSkewForTesting()
        #expect(EdgeDRM.adjustClockSkew(serverDateHeader: "Tue, 15 Nov 2022 08:12:31 GMT"))
        #expect(EdgeDRM.parseHTTPDate("Tue, 15 Nov 2022 08:12:31 GMT") != nil)
        EdgeDRM.resetClockSkewForTesting()
    }

    // MARK: - Config

    @Test("Config backwards-compatible decoding and atomic save")
    func configBackwardsCompatibleDecodingAndSave() throws {
        let legacyJSON = """
        {
          "enabled": true,
          "engine": "edge-tts",
          "fallback_to_say": false,
          "max_chars": 200,
          "rate": "+30%",
          "say_voice": "Tingting",
          "synth_timeout": 30,
          "voice": "en-US-AvaMultilingualNeural",
          "volume": "+0%"
        }
        """
        let decoded = try JSONDecoder().decode(VoiceConfig.self, from: Data(legacyJSON.utf8))
        #expect(decoded.voice == "en-US-AvaMultilingualNeural")
        #expect(decoded.rate == "+30%")
        #expect(decoded.maxChars == 200)
        #expect(!decoded.fallbackToSay)
        #expect(decoded.synthTimeout == 30.0)
        #expect(decoded.pitch == "+0Hz")
        #expect(decoded.speechMode == .summary)
        #expect(decoded.proxyMode == .system)
        #expect(decoded.notifyOnQuestion)
        #expect(decoded.interruptOnNewTurn)

        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("va-cfg-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        try decoded.save(to: tmpURL)
        #expect(VoiceConfig.load(from: tmpURL) == decoded)
    }

    // MARK: - Cleaner

    @Test("Cleaner strips markdown code blocks, tables, URLs and absolute paths")
    func cleanerStripsMarkdownCodeAndPaths() {
        let md = """
        # 总结

        已修复 [config.py](file:///Users/demo/project/config.py) 的问题。

        ```python
        def foo():
            return 42
        ```

        | Col1 | Col2 |
        | ---- | ---- |
        | a    | b    |

        执行 `swift build -c release --product VeryLongExampleName` 完成。
        路径 /Users/demo/project/Sources/App.swift 已更新。
        """
        let cleaned = TextCleaner.cleanMarkdownForSpeech(md, mode: .summary, maxChars: 300)
        #expect(!cleaned.contains("def foo"))
        #expect(!cleaned.contains("Col1"))
        #expect(!cleaned.contains("/Users/demo"))
        #expect(cleaned.contains("config.py"))
        #expect(cleaned.contains("App.swift"))
    }

    @Test("Cleaner respects skipCodeOnly flag")
    func cleanerCodeOnlyRespectsSkipFlag() {
        let codeOnly = "```swift\nprint(1)\n```"
        #expect(
            TextCleaner.cleanMarkdownForSpeech(codeOnly, mode: .summary, skipCodeOnly: false)
                == "已生成代码或内容，请看屏幕。"
        )
        #expect(
            TextCleaner.cleanMarkdownForSpeech(codeOnly, mode: .summary, skipCodeOnly: true)
                == ""
        )
    }

    @Test("Cleaner supports lead, summary and full modes")
    func cleanerModesLeadSummaryFull() {
        let text = "第一句结论非常清晰明确，已经完成了核心重构工作。第二句说明性能显著提升。第三句是更多补充细节和说明文字，用来验证不同播报模式的截断行为是否准确无误。"
        let lead = TextCleaner.cleanMarkdownForSpeech(text, mode: .lead, maxChars: 300, truncationSuffix: "。")
        #expect(lead.contains("第一句结论"))
        #expect(!lead.contains("第三句"))

        let summary = TextCleaner.cleanMarkdownForSpeech(text, mode: .summary, maxChars: 35, truncationSuffix: "…详情看屏")
        #expect(summary.hasSuffix("…详情看屏"))

        let full = TextCleaner.cleanMarkdownForSpeech(text, mode: .full, maxChars: 20, truncationSuffix: "…")
        #expect(full.contains("第三句"))
        #expect(!full.hasSuffix("…"))
    }

    @Test("Pipelining splitter keeps the first chunk short")
    func splitForPipeliningKeepsShortFirstChunk() {
        let text = "由于之前系统代理不可用导致连接超时三十秒，我们现在加入了短超时快速直连回退和自动降级逻辑。后续的播放体验将会非常流畅跟手。"
        let chunks = TextCleaner.splitForPipelining(text)
        #expect(chunks.count >= 2)
        #expect(chunks[0].count <= 55)
    }

    // MARK: - Transcript

    @Test("Transcript reader fetches latest reply and resolves truncated_fields")
    func transcriptTailReadsLatestReplyAndFullFallback() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("va-tr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let transcript = dir.appendingPathComponent("transcript.jsonl")
        let full = dir.appendingPathComponent("transcript_full.jsonl")

        let lines = [
            #"{"type":"USER_INPUT","step_index":1,"content":"旧问题"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":2,"content":"旧回复"}"#,
            #"{"type":"USER_INPUT","step_index":3,"content":"新问题"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":4,"content":"截断...","truncated_fields":["content"]}"#,
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let fullLines = [
            #"{"type":"PLANNER_RESPONSE","step_index":4,"content":"这是完整的长回复内容"}"#
        ]
        try (fullLines.joined(separator: "\n") + "\n").write(to: full, atomically: true, encoding: .utf8)

        #expect(TranscriptReader.extractLatestReply(from: transcript.path) == "这是完整的长回复内容")
    }

    @Test("Transcript reader ignores replies before the last USER_INPUT")
    func transcriptIgnoresPreviousTurnReply() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("va-tr2-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let content = """
        {"type":"USER_INPUT","step_index":1,"content":"q1"}
        {"type":"PLANNER_RESPONSE","step_index":2,"content":"a1"}
        {"type":"USER_INPUT","step_index":3,"content":"q2"}
        """
        try content.write(to: tmp, atomically: true, encoding: .utf8)
        #expect(TranscriptReader.extractLatestReply(from: tmp.path) == "")
    }

    // MARK: - HookHandler

    @Test("PreInvocation only interrupts on invocationNum == 0")
    func hookHandlerPreInvocationFiltersByInvocationNum() {
        let cfg = VoiceConfig()
        let first = Data(#"{"hookEventName":"PreInvocation","invocationNum":0}"#.utf8)
        let followUp = Data(#"{"hookEventName":"PreInvocation","invocationNum":3}"#.utf8)
        #expect(HookHandler.handlePayload(first, config: cfg) == .stop)
        #expect(HookHandler.handlePayload(followUp, config: cfg) == .none)
    }

    @Test("PreToolUse notifies on ask_question only when enabled")
    func hookHandlerPreToolUseAskQuestion() {
        var cfg = VoiceConfig()
        let payload = Data("""
        {"hookEventName":"PreToolUse","toolCall":{"name":"ask_question","args":{"questions":[{"question":"选择哪种架构？"}]}}}
        """.utf8)
        #expect(HookHandler.handlePayload(payload, config: cfg) == .speak("需要你确认：选择哪种架构？"))

        let otherTool = Data(#"{"hookEventName":"PreToolUse","toolCall":{"name":"run_command","args":{}}}"#.utf8)
        #expect(HookHandler.handlePayload(otherTool, config: cfg) == .none)

        cfg.notifyOnQuestion = false
        #expect(HookHandler.handlePayload(payload, config: cfg) == .none)
    }

    @Test("Stop handles normal reply, error, limit, and invalid JSON")
    func hookHandlerStopEventsAndInvalidJSON() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("va-hook-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try #"{"type":"PLANNER_RESPONSE","content":"重构已完成"}"#.write(to: tmp, atomically: true, encoding: .utf8)

        let cfg = VoiceConfig()
        let stopOK = Data(#"{"hookEventName":"Stop","terminationReason":"NO_TOOL_CALL","transcriptPath":"\#(tmp.path)"}"#.utf8)
        #expect(HookHandler.handlePayload(stopOK, config: cfg) == .speak("重构已完成"))

        let stopErr = Data(#"{"hookEventName":"Stop","terminationReason":"ERROR"}"#.utf8)
        #expect(HookHandler.handlePayload(stopErr, config: cfg) == .speak("任务执行出错，请看一下。"))

        let stopLimit = Data(#"{"hookEventName":"Stop","terminationReason":"MAX_INVOCATIONS"}"#.utf8)
        #expect(HookHandler.handlePayload(stopLimit, config: cfg) == .speak("任务已达到上限，请看一下。"))

        #expect(HookHandler.handlePayload(Data("not json".utf8), config: cfg) == .none)
    }

    // MARK: - IPC

    @Test("Unix socket IPC round-trip")
    func ipcRoundTrip() throws {
        let sockURL = URL(fileURLWithPath: "/tmp/va-test-\(String(UUID().uuidString.prefix(8))).sock")
        defer { unlink(sockURL.path) }

        let server = IPCServer(socketURL: sockURL) { req in
            IPCResponse(ok: true, state: "idle", message: "echo:\(req.cmd)")
        }
        try server.start()
        defer { server.stop() }

        let resp = IPCClient.send(IPCRequest(cmd: "ping"), socketURL: sockURL, timeoutMs: 800)
        #expect(resp == IPCResponse(ok: true, state: "idle", message: "echo:ping"))
    }
}
