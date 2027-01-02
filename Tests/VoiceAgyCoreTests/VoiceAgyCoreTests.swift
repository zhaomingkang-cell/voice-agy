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

    // MARK: - Phase 1: Config, IPC, Hook Events, Scene DND, Queue

    @Test("Legacy config gets Phase 1 defaults and clamps bannerDuration")
    func configPhase1DefaultsAndRoundTrip() throws {
        let legacyJSON = """
        {
          "enabled": true,
          "engine": "edge-tts",
          "voice": "zh-CN-XiaoxiaoNeural",
          "banner_duration": 99
        }
        """
        let decoded = try JSONDecoder().decode(VoiceConfig.self, from: Data(legacyJSON.utf8))
        #expect(decoded.queueBehavior == .queue)
        #expect(decoded.announceSourcePrefix)
        #expect(!decoded.headphonesOnly)
        #expect(decoded.muteDuringMeeting)
        #expect(decoded.foregroundPolicy == .alwaysSpeak)
        #expect(decoded.foregroundBundleIDs == ["com.google.antigravity"])
        #expect(decoded.bannerEnabled)
        #expect(decoded.bannerPosition == .topRight)
        #expect(decoded.bannerDuration == 20.0)

        var updated = decoded
        updated.queueBehavior = .interrupt
        updated.headphonesOnly = true
        updated.foregroundPolicy = .bannerOnly
        updated.bannerPosition = .topCenter
        updated.bannerDuration = 1.0
        updated = VoiceConfig(
            queueBehavior: updated.queueBehavior,
            headphonesOnly: updated.headphonesOnly,
            foregroundPolicy: updated.foregroundPolicy,
            bannerPosition: updated.bannerPosition,
            bannerDuration: updated.bannerDuration
        )
        #expect(updated.bannerDuration == 2.0)

        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("va-p1-cfg-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        try updated.save(to: tmpURL)
        #expect(VoiceConfig.load(from: tmpURL) == updated)
    }

    @Test("IPCRequest supports legacy and extended payloads")
    func ipcRequestBackwardsCompatibility() throws {
        let legacy = Data(#"{"cmd":"speak","text":"hello"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(IPCRequest.self, from: legacy)
        #expect(decodedLegacy.cmd == "speak")
        #expect(decodedLegacy.text == "hello")
        #expect(decodedLegacy.rawText == nil)
        #expect(decodedLegacy.eventKind == nil)
        #expect(decodedLegacy.bypassDND == nil)

        let rich = IPCRequest(
            cmd: "speak",
            text: "摘要",
            rawText: "完整内容",
            title: "回复完成",
            source: "demo-repo",
            eventKind: .reply,
            bypassDND: true
        )
        let data = try JSONEncoder().encode(rich)
        let decodedRich = try JSONDecoder().decode(IPCRequest.self, from: data)
        #expect(decodedRich == rich)
    }

    @Test("HookHandler.handleEvent extracts source and event metadata")
    func hookHandlerEventMetadataAndSourceExtraction() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("va-hook-meta-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try #"{"type":"PLANNER_RESPONSE","content":"已完成测试"}"#.write(to: tmp, atomically: true, encoding: .utf8)

        let cfg = VoiceConfig()
        let stopPayload = Data(#"{"hookEventName":"Stop","terminationReason":"NO_TOOL_CALL","transcriptPath":"\#(tmp.path)","workspaceRoots":["/workspace/demo-app"]}"#.utf8)
        let action = HookHandler.handleEvent(stopPayload, config: cfg)
        guard case .speak(let payload) = action else {
            Issue.record("Expected .speak action")
            return
        }
        #expect(payload.title == "回复完成")
        #expect(payload.source == "demo-app")
        #expect(payload.eventKind == .reply)
        #expect(payload.cleanedText == "已完成测试")
        #expect(payload.rawText == "已完成测试")

        let questionPayload = Data(#"{"hookEventName":"PreToolUse","cwd":"/tmp/other-proj","toolCall":{"name":"ask_question","args":{"questions":[{"question":"是否继续？"}]}}}"#.utf8)
        if case .speak(let q) = HookHandler.handleEvent(questionPayload, config: cfg) {
            #expect(q.eventKind == .question)
            #expect(q.title == "需要你确认")
            #expect(q.source == "other-proj")
        } else {
            Issue.record("Expected question .speak action")
        }

        let errPayload = Data(#"{"hookEventName":"Stop","terminationReason":"ERROR","conversationId":"1234567890"}"#.utf8)
        if case .speak(let e) = HookHandler.handleEvent(errPayload, config: cfg) {
            #expect(e.eventKind == .error)
            #expect(e.title == "任务出错")
            #expect(e.source == "会话 123456")
        } else {
            Issue.record("Expected error .speak action")
        }
    }

    @Test("ScenePolicyEvaluator enforces DND priority matrix")
    func scenePolicyEvaluatorMatrix() {
        let baseCfg = VoiceConfig(
            headphonesOnly: false,
            muteDuringMeeting: true,
            foregroundPolicy: .alwaysSpeak,
            bannerEnabled: true
        )

        let normal = AudioEnvironmentSnapshot(headphonesConnected: false, microphoneInUse: false, targetAppFrontmost: false)
        #expect(ScenePolicyEvaluator.evaluate(snapshot: normal, config: baseCfg) == .speakAndBanner)

        // Meeting active -> bannerOnly (or silent when banner disabled)
        let meeting = AudioEnvironmentSnapshot(headphonesConnected: true, microphoneInUse: true, targetAppFrontmost: false)
        #expect(ScenePolicyEvaluator.evaluate(snapshot: meeting, config: baseCfg) == .bannerOnly(reason: "会议/麦克风占用中"))
        #expect(ScenePolicyEvaluator.evaluate(snapshot: meeting, config: baseCfg, bypassDND: true) == .speakAndBanner)

        var noBannerCfg = baseCfg
        noBannerCfg.bannerEnabled = false
        #expect(ScenePolicyEvaluator.evaluate(snapshot: meeting, config: noBannerCfg) == .silent(reason: "会议/麦克风占用中"))

        // Headphones only
        var hpCfg = baseCfg
        hpCfg.headphonesOnly = true
        #expect(ScenePolicyEvaluator.evaluate(snapshot: normal, config: hpCfg) == .bannerOnly(reason: "未连接耳机"))
        let withHP = AudioEnvironmentSnapshot(headphonesConnected: true, microphoneInUse: false, targetAppFrontmost: false)
        #expect(ScenePolicyEvaluator.evaluate(snapshot: withHP, config: hpCfg) == .speakAndBanner)

        // Foreground policies
        let front = AudioEnvironmentSnapshot(headphonesConnected: true, microphoneInUse: false, targetAppFrontmost: true)
        #expect(ScenePolicyEvaluator.evaluate(snapshot: front, config: baseCfg) == .speakAndBanner)

        var fgBannerCfg = baseCfg
        fgBannerCfg.foregroundPolicy = .bannerOnly
        #expect(ScenePolicyEvaluator.evaluate(snapshot: front, config: fgBannerCfg) == .bannerOnly(reason: "Antigravity 在前台"))

        var fgSilentCfg = baseCfg
        fgSilentCfg.foregroundPolicy = .silent
        #expect(ScenePolicyEvaluator.evaluate(snapshot: front, config: fgSilentCfg) == .silent(reason: "Antigravity 在前台"))
    }

    @Test("SpeechEngine queues items, deduplicates, caps at 6, prefixes source switches, skips and stops")
    @MainActor
    func speechEngineQueueLifecycle() async {
        let engine = SpeechEngine()
        var playedTexts: [String] = []
        var gates: [CheckedContinuation<Void, Never>] = []

        engine.customPlayHandler = { text, _, _ in
            playedTexts.append(text)
            await withCheckedContinuation { cont in
                gates.append(cont)
            }
        }

        let cfg = VoiceConfig(queueBehavior: .queue, announceSourcePrefix: true)
        engine.enqueue(SpeechQueueItem(text: "第一条", title: "回复完成", source: "proj-a", eventKind: .reply), config: cfg)
        engine.enqueue(SpeechQueueItem(text: "第一条", title: "回复完成", source: "proj-a", eventKind: .reply), config: cfg) // duplicate of current
        engine.enqueue(SpeechQueueItem(text: "第二条", title: "回复完成", source: "proj-b", eventKind: .reply), config: cfg)
        engine.enqueue(SpeechQueueItem(text: "第二条", title: "回复完成", source: "proj-b", eventKind: .reply), config: cfg) // duplicate of last queued

        #expect(engine.currentItem?.text == "第一条")
        #expect(engine.pendingQueue.count == 1)

        // Fill past maxQueueSize (6): [第二条, 消息3..消息9] -> keeps last 6 [消息4..消息9]
        for i in 3...9 {
            engine.enqueue(SpeechQueueItem(text: "消息\(i)", title: "回复完成", source: "proj-b", eventKind: .reply), config: cfg)
        }
        #expect(engine.pendingQueue.count == SpeechEngine.maxQueueSize)
        #expect(engine.pendingQueue.first?.text == "消息4")
        #expect(engine.pendingQueue.last?.text == "消息9")

        // Skip current -> jumps straight to 消息4 with source prefix because backlog/source switched to proj-b
        engine.skipCurrent(config: cfg)
        await Task.yield()
        await Task.yield()
        #expect(engine.currentItem?.text == "消息4")
        #expect(playedTexts.last?.hasPrefix("proj-b：消息4") == true)

        // Finish all remaining items cleanly or stop
        engine.stop()
        #expect(engine.currentItem == nil)
        #expect(engine.pendingQueue.isEmpty)
        #expect(engine.playbackState == .idle)

        for gate in gates {
            gate.resume()
        }
    }

    // MARK: - Phase 2: Spoken Tag, Heuristic Summary, SpeechSummarizer

    @Test("Phase 2 config defaults, clamping, and ai-summary mode round-trip")
    func configPhase2DefaultsAndRoundTrip() throws {
        let legacy = Data(#"{"enabled":true,"summary_timeout":99}"#.utf8)
        let decoded = try JSONDecoder().decode(VoiceConfig.self, from: legacy)
        #expect(decoded.preferSpokenTag)
        #expect(decoded.summaryProvider == .auto)
        #expect(decoded.summaryBaseURL == "")
        #expect(decoded.summaryModel == "")
        #expect(decoded.summaryTimeout == 10.0)

        let updated = VoiceConfig(
            speechMode: .aiSummary,
            preferSpokenTag: false,
            summaryProvider: .openaiCompat,
            summaryBaseURL: "http://127.0.0.1:11434",
            summaryModel: "qwen3:1.7b",
            summaryTimeout: 0.5
        )
        #expect(updated.summaryTimeout == 1.5)
        let encoded = try JSONEncoder().encode(updated)
        let roundTrip = try JSONDecoder().decode(VoiceConfig.self, from: encoded)
        #expect(roundTrip == updated)
    }

    @Test("Cleaner extracts <spoken> tag outside code blocks and prefers last match")
    func cleanerExtractsSpokenTagSafely() {
        let md = """
        背景说明如下：
        ```xml
        <spoken>代码块里的示例不要提取</spoken>
        ```
        <spoken>第一条旧标签</spoken>
        这里还有详细解释 `/Users/demo/project/App.swift`。
        <spoken>已修复 **登录刷新**，测试全部通过。</spoken>
        """
        #expect(TextCleaner.extractSpokenTag(from: md) == "已修复 登录刷新，测试全部通过。")

        let onlyCode = "```html\n<spoken>忽略我</spoken>\n```"
        #expect(TextCleaner.extractSpokenTag(from: onlyCode) == nil)
    }

    @Test("Heuristic summary prioritizes conclusion paragraph over long intro")
    func cleanerHeuristicSummaryPrioritizesConclusion() {
        let md = """
        这里是很长的背景铺垫，描述了昨天下午讨论会议中的历史上下文以及一些次要的排查过程，并没有直接给出答案。

        ```swift
        func verboseHelper() { print("noise") }
        ```

        ## 结论
        已完成数据库索引优化，查询耗时从 800 毫秒降到 40 毫秒，全部单元测试通过。
        """
        let summary = TextCleaner.extractHeuristicSummary(md, maxChars: 160, suffix: "。")
        #expect(summary.contains("已完成数据库索引优化"))
        #expect(!summary.contains("verboseHelper"))
        #expect(!summary.contains("历史上下文"))
    }

    @Test("HookHandler marks hasExplicitSpokenTag when transcript contains <spoken>")
    func hookHandlerMarksExplicitSpokenTag() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("va-hook-spoken-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try #"{"type":"PLANNER_RESPONSE","content":"冗长正文。\n<spoken>构建完成，一切正常。</spoken>"}"#
            .write(to: tmp, atomically: true, encoding: .utf8)

        let cfg = VoiceConfig(speechMode: .aiSummary, preferSpokenTag: true)
        let stopPayload = Data(#"{"hookEventName":"Stop","terminationReason":"NO_TOOL_CALL","transcriptPath":"\#(tmp.path)"}"#.utf8)
        guard case .speak(let payload) = HookHandler.handleEvent(stopPayload, config: cfg) else {
            Issue.record("Expected .speak")
            return
        }
        #expect(payload.hasExplicitSpokenTag)
        #expect(payload.cleanedText == "构建完成，一切正常。")
    }

    @Test("SpeechSummarizer URL normalization and localhost detection")
    func speechSummarizerURLAndLocalhostHelpers() {
        #expect(SpeechSummarizer.isLocalhostHost("127.0.0.1"))
        #expect(SpeechSummarizer.isLocalhostHost("localhost"))
        #expect(SpeechSummarizer.isLocalhostHost("::1"))
        #expect(SpeechSummarizer.isLocalhostHost("macbook.local"))
        #expect(!SpeechSummarizer.isLocalhostHost("api.openai.com"))

        #expect(
            SpeechSummarizer.resolveChatCompletionsURL(from: "http://127.0.0.1:11434")?.absoluteString
                == "http://127.0.0.1:11434/v1/chat/completions"
        )
        #expect(
            SpeechSummarizer.resolveChatCompletionsURL(from: "http://127.0.0.1:1234/v1/")?.absoluteString
                == "http://127.0.0.1:1234/v1/chat/completions"
        )
        #expect(
            SpeechSummarizer.resolveChatCompletionsURL(from: "https://example.com/v1/chat/completions")?.absoluteString
                == "https://example.com/v1/chat/completions"
        )
    }

    @Test("SpeechSummarizer handles spoken tag, OpenAI-compat with <think> strip, and HTTP 500 fallback")
    func speechSummarizerTiersAndFallback() async {
        // Tier 1: <spoken> bypasses LLM
        let spokenCfg = VoiceConfig(speechMode: .aiSummary, preferSpokenTag: true, summaryProvider: .openaiCompat)
        let tier1 = await SpeechSummarizer.summarize(
            rawText: "长背景内容<spoken>直接朗读这段摘要。</spoken>",
            fallbackCleanedText: "长背景内容",
            config: spokenCfg
        )
        #expect(tier1.tier == .spokenTag)
        #expect(tier1.text == "直接朗读这段摘要。")

        // Tier 2b: OpenAI-compatible mock URLProtocol with Bearer header and <think> tag
        let mockConfig = URLSessionConfiguration.ephemeral
        mockConfig.protocolClasses = [MockSummaryURLProtocol.self]
        let mockSession = URLSession(configuration: mockConfig)

        nonisolated(unsafe) var capturedAuth: String?
        MockSummaryURLProtocol.handler = { req in
            capturedAuth = req.value(forHTTPHeaderField: "Authorization")
            let body = #"{"choices":[{"message":{"content":"<think>先分析一下</think>\n已完成缓存重构，所有测试通过。"}}]}"#
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(body.utf8))
        }

        let llmCfg = VoiceConfig(
            speechMode: .aiSummary,
            preferSpokenTag: true,
            summaryProvider: .openaiCompat,
            summaryBaseURL: "http://127.0.0.1:11434",
            summaryModel: "qwen3:1.7b"
        )
        let longIntro = String(repeating: "背景说明内容。", count: 12)
        let longReply = longIntro + "\n\n## 结论\n已完成缓存重构，所有测试通过。"
        let tier2 = await SpeechSummarizer.summarize(
            rawText: longReply,
            fallbackCleanedText: longIntro,
            config: llmCfg,
            apiKey: "test-token",
            session: mockSession
        )
        #expect(capturedAuth == "Bearer test-token")
        #expect(tier2.tier == .openaiCompat)
        #expect(tier2.text == "已完成缓存重构，所有测试通过。")
        #expect(!tier2.text.contains("先分析一下"))

        // Tier 2b error -> Tier 3 heuristic fallback
        MockSummaryURLProtocol.handler = { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (resp, Data("server error".utf8))
        }
        let tier3 = await SpeechSummarizer.summarize(
            rawText: longReply,
            fallbackCleanedText: longIntro,
            config: llmCfg,
            apiKey: nil,
            session: mockSession
        )
        #expect(tier3.tier == .heuristic)
        #expect(tier3.text.contains("已完成缓存重构"))
        #expect(tier3.fallbackNote != nil)
        MockSummaryURLProtocol.handler = nil
    }

    // MARK: - Phase 3: OpenAI-Compatible HTTP TTS

    @Test("Phase 3 config defaults, format normalization, and custom-http round-trip")
    func configPhase3DefaultsAndRoundTrip() throws {
        let legacy = Data(#"{"enabled":true,"http_tts_format":"ogg"}"#.utf8)
        let decoded = try JSONDecoder().decode(VoiceConfig.self, from: legacy)
        #expect(decoded.httpTTSBaseURL == VoiceConfig.defaultHTTPTTSBaseURL)
        #expect(decoded.httpTTSModel == VoiceConfig.defaultHTTPTTSModel)
        #expect(decoded.httpTTSVoice == VoiceConfig.defaultHTTPTTSVoice)
        #expect(decoded.httpTTSFormat == "mp3")

        let custom = VoiceConfig(
            engine: .customHTTP,
            httpTTSBaseURL: "http://127.0.0.1:8880/v1/audio/speech",
            httpTTSModel: "kokoro",
            httpTTSVoice: "zf_xiaoyi",
            httpTTSFormat: "WAV"
        )
        #expect(custom.httpTTSFormat == "wav")
        #expect(custom.activeVoice == "zf_xiaoyi")

        let encoded = try JSONEncoder().encode(custom)
        let roundTrip = try JSONDecoder().decode(VoiceConfig.self, from: encoded)
        #expect(roundTrip == custom)
    }

    @Test("OpenAICompatibleTTS URL resolution and speed multiplier mapping")
    func openAICompatibleTTSHelpers() {
        #expect(
            OpenAICompatibleTTS.resolveSpeechURL(from: "http://127.0.0.1:8000")?.absoluteString
                == "http://127.0.0.1:8000/v1/audio/speech"
        )
        #expect(
            OpenAICompatibleTTS.resolveSpeechURL(from: "http://127.0.0.1:8880/v1/")?.absoluteString
                == "http://127.0.0.1:8880/v1/audio/speech"
        )
        #expect(
            OpenAICompatibleTTS.resolveSpeechURL(from: "https://api.openai.com/v1/audio/speech")?.absoluteString
                == "https://api.openai.com/v1/audio/speech"
        )
        #expect(OpenAICompatibleTTS.resolveSpeechURL(from: "ftp://example.com") == nil)
        #expect(OpenAICompatibleTTS.resolveSpeechURL(from: "") == nil)

        #expect(OpenAICompatibleTTS.speedMultiplier(fromRatePercent: "+0%") == 1.0)
        #expect(OpenAICompatibleTTS.speedMultiplier(fromRatePercent: "+25%") == 1.25)
        #expect(OpenAICompatibleTTS.speedMultiplier(fromRatePercent: "-30%") == 0.7)
        #expect(OpenAICompatibleTTS.speedMultiplier(fromRatePercent: "+500%") == 4.0)
        #expect(OpenAICompatibleTTS.speedMultiplier(fromRatePercent: "-95%") == 0.25)
    }

    @Test("OpenAICompatibleTTS synthesizeChunk and testConnection handle success, 401, and empty body")
    func openAICompatibleTTSMockRoundTrip() async throws {
        let mockConfig = URLSessionConfiguration.ephemeral
        mockConfig.protocolClasses = [MockHTTPTTSURLProtocol.self]
        let mockSession = URLSession(configuration: mockConfig)

        nonisolated(unsafe) var capturedMethod: String?
        nonisolated(unsafe) var capturedPath: String?
        nonisolated(unsafe) var capturedAuth: String?
        nonisolated(unsafe) var capturedBody: [String: Any]?

        let fakeAudio = Data([0x52, 0x49, 0x46, 0x46, 0x01, 0x02, 0x03, 0x04])
        MockHTTPTTSURLProtocol.handler = { req in
            capturedMethod = req.httpMethod
            capturedPath = req.url?.path
            capturedAuth = req.value(forHTTPHeaderField: "Authorization")
            if let bodyData = Self.readRequestBody(req) {
                capturedBody = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
            }
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, fakeAudio)
        }

        let audio = try await OpenAICompatibleTTS.synthesizeChunk(
            text: "你好世界",
            baseURL: "http://127.0.0.1:8000",
            model: "kokoro",
            voice: "zf_xiaoxiao",
            responseFormat: "wav",
            rate: "+20%",
            apiKey: "secret-key",
            session: mockSession
        )
        #expect(audio == fakeAudio)
        #expect(capturedMethod == "POST")
        #expect(capturedPath == "/v1/audio/speech")
        #expect(capturedAuth == "Bearer secret-key")
        #expect(capturedBody?["model"] as? String == "kokoro")
        #expect(capturedBody?["input"] as? String == "你好世界")
        #expect(capturedBody?["voice"] as? String == "zf_xiaoxiao")
        #expect(capturedBody?["response_format"] as? String == "wav")
        #expect((capturedBody?["speed"] as? Double) == 1.2)

        let cfg = VoiceConfig(
            engine: .customHTTP,
            httpTTSBaseURL: "http://127.0.0.1:8000",
            httpTTSModel: "kokoro",
            httpTTSVoice: "zf_xiaoxiao",
            httpTTSFormat: "wav"
        )
        let connResult = await OpenAICompatibleTTS.testConnection(config: cfg, apiKey: "secret-key", session: mockSession)
        if case .success(let info) = connResult {
            #expect(info.byteCount == fakeAudio.count)
            #expect(info.latencyMs >= 1)
        } else {
            Issue.record("Expected testConnection success")
        }

        // 401 error
        MockHTTPTTSURLProtocol.handler = { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (resp, Data("Unauthorized".utf8))
        }
        do {
            _ = try await OpenAICompatibleTTS.synthesizeChunk(
                text: "测试",
                baseURL: "http://127.0.0.1:8000",
                model: "kokoro",
                voice: "zf_xiaoxiao",
                session: mockSession
            )
            Issue.record("Expected 401 error")
        } catch let err as OpenAICompatibleTTSError {
            #expect(err == .httpError(401, "Unauthorized"))
        }

        // Empty body error
        MockHTTPTTSURLProtocol.handler = { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }
        do {
            _ = try await OpenAICompatibleTTS.synthesizeChunk(
                text: "测试",
                baseURL: "http://127.0.0.1:8000",
                model: "kokoro",
                voice: "zf_xiaoxiao",
                session: mockSession
            )
            Issue.record("Expected emptyAudio error")
        } catch let err as OpenAICompatibleTTSError {
            #expect(err == .emptyAudio)
        }

        MockHTTPTTSURLProtocol.handler = nil
    }

    // MARK: - Performance & Root-Cause Refactored Suites

    @Test("StreamingAudioPlayer parses chunked WAV stream before EOF and stops cleanly")
    func streamingAudioPlayerWAVStreamingAndStop() async throws {
        // Minimal 16kHz mono 16-bit PCM WAV (0.15s of silence = 4800 bytes PCM)
        let sampleRate: UInt32 = 16000
        let pcmBytes = 4800
        var wav = Data()
        wav.append(contentsOf: "RIFF".utf8)
        var chunkSize = UInt32(36 + pcmBytes).littleEndian
        wav.append(Data(bytes: &chunkSize, count: 4))
        wav.append(contentsOf: "WAVEfmt ".utf8)
        var subchunk1 = UInt32(16).littleEndian
        wav.append(Data(bytes: &subchunk1, count: 4))
        var audioFormat = UInt16(1).littleEndian
        var numChannels = UInt16(1).littleEndian
        var sr = sampleRate.littleEndian
        var byteRate = (sampleRate * 2).littleEndian
        var blockAlign = UInt16(2).littleEndian
        var bitsPerSample = UInt16(16).littleEndian
        wav.append(Data(bytes: &audioFormat, count: 2))
        wav.append(Data(bytes: &numChannels, count: 2))
        wav.append(Data(bytes: &sr, count: 4))
        wav.append(Data(bytes: &byteRate, count: 4))
        wav.append(Data(bytes: &blockAlign, count: 2))
        wav.append(Data(bytes: &bitsPerSample, count: 2))
        wav.append(contentsOf: "data".utf8)
        var dataSize = UInt32(pcmBytes).littleEndian
        wav.append(Data(bytes: &dataSize, count: 4))
        wav.append(Data(repeating: 0, count: pcmBytes))

        let player = try StreamingAudioPlayer(fileTypeHint: StreamingAudioPlayer.fileTypeHint(forFormat: "wav"), volume: 0.0)
        // Feed in tiny 512-byte chunks before finishInput()
        var offset = 0
        while offset < wav.count {
            let end = min(offset + 512, wav.count)
            try player.feed(wav.subdata(in: offset..<end))
            offset = end
        }
        #expect(player.packetsEnqueued > 0)
        player.pause()
        player.resume()
        player.stopImmediately()
        await player.waitUntilFinished()

        // Also test zero-packet finishInput() never hangs
        let emptyPlayer = try StreamingAudioPlayer(fileTypeHint: StreamingAudioPlayer.fileTypeHint(forFormat: "mp3"), volume: 0.0)
        emptyPlayer.finishInput()
        await emptyPlayer.waitUntilFinished()
    }

    @Test("TranscriptReader reverse scanner handles >64KB lines, UTF-8 boundaries, and prose USER_INPUT")
    func transcriptReaderReverseScanEdgeCases() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("va-tr-rev-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tr = dir.appendingPathComponent("transcript.jsonl")
        let full = dir.appendingPathComponent("transcript_full.jsonl")

        // 150KB single reply spanning 3x 64KB chunks with multi-byte UTF-8 and literal "USER_INPUT" in prose
        let longReply = String(repeating: "中文测试边界内容。", count: 5600) + " 这句话提到 USER_INPUT 但不是用户输入事件。"
        let lines = [
            #"{"type":"USER_INPUT","step_index":1,"content":"问题1"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":2,"content":"\#(longReply)"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":3,"content":"   "}"#,
            #"{"type":"LOG","step_index":4,"content":"\#(String(repeating: "x", count: 70000))"}"#,
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: tr, atomically: true, encoding: .utf8)
        let extracted = TranscriptReader.extractLatestReply(from: tr.path)
        #expect(extracted == longReply)

        // Test reverse lookup in transcript_full.jsonl with large gap after matching step
        let lines2 = [
            #"{"type":"USER_INPUT","step_index":10,"content":"问题2"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":11,"content":"截断","truncated_fields":["content"]}"#,
        ]
        try (lines2.joined(separator: "\n") + "\n").write(to: tr, atomically: true, encoding: .utf8)
        let fullLines = [
            #"{"type":"PLANNER_RESPONSE","step_index":11,"content":"完整长回复11"}"#,
            #"{"type":"LOG","step_index":12,"content":"\#(String(repeating: "z", count: 90000))"}"#,
        ]
        try (fullLines.joined(separator: "\n") + "\n").write(to: full, atomically: true, encoding: .utf8)
        #expect(TranscriptReader.extractLatestReply(from: tr.path) == "完整长回复11")
    }

    @Test("TextCleaner UTF-8 scanner handles unclosed fences, 200KB stress, and analyzeForSpeech")
    func textCleanerUTF8EdgeCasesAndStress() {
        let unclosed = "前置说明。\n```swift\nlet a = 1\n<spoken>不要提取</spoken>\n未闭合"
        let res = TextCleaner.analyzeForSpeech(unclosed, config: VoiceConfig())
        #expect(!res.hasExplicitSpokenTag)
        #expect(res.cleanedText == "前置说明。")

        let arrowAndAlert = "> [!NOTE] 核心路径 /a/b/c/Demo.swift -> 已完成\n- 条目一 => 通过\n- **粗体** → 正常"
        let cleaned = TextCleaner.cleanMarkdownForSpeech(arrowAndAlert, mode: .full)
        #expect(cleaned.contains("Demo.swift，已完成"))
        #expect(cleaned.contains("条目一，通过"))
        #expect(cleaned.contains("粗体，正常"))
        #expect(!cleaned.contains("[!NOTE]"))

        let block = "### 标题\n\n正文含 [链接](https://example.com) 和 `swift build`。\n\n```js\nconsole.log(1)\n```\n\n"
        let huge = String(repeating: block, count: 2000) + "\n## 结论\n压力测试通过。"
        let summary = TextCleaner.extractHeuristicSummary(huge, maxChars: 160, suffix: "。")
        #expect(summary.contains("压力测试通过"))
    }

    @Test("IPCServer handles 16 concurrent clients and 512KB payload without truncation")
    func ipcAsyncConcurrencyAndLargePayload() async throws {
        let sockURL = URL(fileURLWithPath: "/tmp/va-conc-\(String(UUID().uuidString.prefix(8))).sock")
        defer { unlink(sockURL.path) }

        let server = IPCServer(socketURL: sockURL) { req in
            if req.cmd == "slow" {
                try? await Task.sleep(for: .milliseconds(120))
            }
            return IPCResponse(ok: true, state: "idle", message: "\(req.cmd):\(req.rawText?.utf8.count ?? 0)")
        }
        try server.start()
        defer { server.stop() }

        let bigText = String(repeating: "A", count: 512 * 1024)
        let results = await withTaskGroup(of: IPCResponse?.self) { group in
            for i in 0..<16 {
                group.addTask {
                    let req: IPCRequest
                    if i == 0 {
                        req = IPCRequest(cmd: "slow")
                    } else if i == 1 {
                        req = IPCRequest(cmd: "big", text: "ok", rawText: bigText)
                    } else {
                        req = IPCRequest(cmd: "fast-\(i)")
                    }
                    return IPCClient.send(req, socketURL: sockURL, timeoutMs: 1500)
                }
            }
            var out: [IPCResponse?] = []
            for await r in group { out.append(r) }
            return out
        }
        #expect(results.count == 16)
        #expect(results.allSatisfy { $0?.ok == true })
        #expect(results.contains { $0?.message == "big:\(512 * 1024)" })
        #expect(results.contains { $0?.message == "slow:0" })
    }

    @Test("EdgeDRM POSIX date formatting, MUID hex, and zero-copy frame parser")
    func edgeDRMAndFrameSliceHelpers() {
        let fixed = Date(timeIntervalSince1970: 1_700_000_000.0)
        #expect(EdgeDRM.jsUTCDateString(date: fixed) == "Tue Nov 14 2023 22:13:20 GMT+0000 (Coordinated Universal Time)")

        let muid = EdgeDRM.generateMUID()
        #expect(muid.count == 32)
        #expect(muid.allSatisfy { ("0"..."9").contains($0) || ("A"..."F").contains($0) })

        let header = "X-RequestId:abc\r\nContent-Type:audio/mpeg\r\nPath:audio\r\n"
        var frame = Data([UInt8(header.utf8.count >> 8), UInt8(header.utf8.count & 0xFF)])
        frame.append(contentsOf: header.utf8)
        let fakeMP3 = Data([0xFF, 0xF3, 0x48, 0xC4])
        frame.append(fakeMP3)
        #expect(EdgeTTS.extractAudioSlice(from: frame) == fakeMP3)

        let badHeader = "Content-Type:application/json\r\nPath:turn.end\r\n"
        var badFrame = Data([UInt8(badHeader.utf8.count >> 8), UInt8(badHeader.utf8.count & 0xFF)])
        badFrame.append(contentsOf: badHeader.utf8)
        badFrame.append(contentsOf: "{}".utf8)
        #expect(EdgeTTS.extractAudioSlice(from: badFrame) == nil)
    }

    @Test("SpeechSummarizer streams SSE chunks, strips split <think> tags, and emits sentences")
    func speechSummarizerSSEStreaming() async {
        let mockConfig = URLSessionConfiguration.ephemeral
        mockConfig.protocolClasses = [MockSummarySSEURLProtocol.self]
        let mockSession = URLSession(configuration: mockConfig)

        let sse = [
            #"data: {"choices":[{"delta":{"content":"<thi"}}]}"#,
            #"data: {"choices":[{"delta":{"content":"nk>内部推理过程</thi"}}]}"#,
            #"data: {"choices":[{"delta":{"content":"nk>已完成核心重构。"}}]}"#,
            #"data: {"choices":[{"delta":{"content":"所有测试均已通过。"}}]}"#,
            #"data: [DONE]"#,
        ].joined(separator: "\n\n") + "\n\n"

        MockSummarySSEURLProtocol.handler = { req in
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (resp, Data(sse.utf8))
        }
        defer { MockSummarySSEURLProtocol.handler = nil }

        let cfg = VoiceConfig(
            speechMode: .aiSummary,
            preferSpokenTag: false,
            summaryProvider: .openaiCompat,
            summaryBaseURL: "http://127.0.0.1:11434",
            summaryModel: "qwen3:1.7b"
        )
        let longText = String(repeating: "背景说明内容。", count: 12) + "\n已完成核心重构，所有测试均已通过。"
        var sentences: [String] = []
        var completed: SummaryResult?
        for await ev in SpeechSummarizer.summarizeStream(
            rawText: longText,
            fallbackCleanedText: longText,
            config: cfg,
            apiKey: nil,
            session: mockSession
        ) {
            switch ev {
            case .sentence(let s): sentences.append(s)
            case .completed(let r): completed = r
            }
        }
        #expect(sentences == ["已完成核心重构。", "所有测试均已通过。"])
        #expect(completed?.tier == .openaiCompat)
        #expect(completed?.text == "已完成核心重构。 所有测试均已通过。")
    }

    private static func readRequestBody(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count > 0 {
                data.append(buffer, count: count)
            } else {
                break
            }
        }
        return data.isEmpty ? nil : data
    }
}

private final class MockHTTPTTSURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class MockSummaryURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class MockSummarySSEURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
