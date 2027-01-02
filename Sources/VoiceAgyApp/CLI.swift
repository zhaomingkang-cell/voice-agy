import AppKit
import Foundation
import VoiceAgyCore

enum CLI {
    private static let knownCommands: Set<String> = [
        "hook", "on", "off", "stop", "skip", "pause", "replay", "status",
        "engine", "voice", "rate", "volume", "pitch", "mode", "summary",
        "http-tts", "max-chars", "voices", "test", "queue", "banner", "dnd",
        "bar", "help", "-h", "--help",
        "_speak-detached",
    ]

    static func filterUserArguments(_ rawArgs: [String]) -> [String] {
        var result: [String] = []
        var skipNext = false
        for arg in rawArgs {
            if skipNext {
                skipNext = false
                continue
            }
            if arg.hasPrefix("-psn_") {
                continue
            }
            if arg == "-NSDocumentRevisionsDebugMode" || arg == "-AppleLanguages" {
                skipNext = true
                continue
            }
            result.append(arg)
        }
        return result
    }

    static func shouldRunAsCLI(_ args: [String]) -> Bool {
        guard let first = args.first else { return false }
        return knownCommands.contains(first) || !first.hasPrefix("-")
    }

    static func run(_ args: [String]) -> Int32 {
        guard let command = args.first else { return 0 }
        let rest = Array(args.dropFirst())

        switch command {
        case "hook":
            return runHook()

        case "on":
            var cfg = VoiceConfig.load()
            cfg.enabled = true
            try? cfg.save()
            notifyDaemonReload()
            print("voice-agy 已开启（引擎: \(cfg.engine.rawValue)，音色: \(cfg.activeVoice)，语速: \(cfg.rate)）")
            return 0

        case "off":
            var cfg = VoiceConfig.load()
            cfg.enabled = false
            try? cfg.save()
            _ = IPCClient.send(IPCRequest(cmd: "stop"))
            notifyDaemonReload()
            print("voice-agy 已关闭（已停止当前播报）")
            return 0

        case "stop":
            if IPCClient.send(IPCRequest(cmd: "stop")) != nil {
                print("已停止当前播报")
            } else {
                print("守护服务未运行")
            }
            return 0

        case "skip":
            if IPCClient.send(IPCRequest(cmd: "skip")) != nil {
                print("已跳过当前播报")
                return 0
            }
            print("守护服务未运行")
            return 1

        case "pause":
            if let resp = IPCClient.send(IPCRequest(cmd: "pause")) {
                print("当前状态: \(resp.state ?? "unknown")")
                return 0
            }
            print("守护服务未运行")
            return 1

        case "replay":
            if IPCClient.send(IPCRequest(cmd: "replay")) != nil {
                print("已重播上一条语音")
                return 0
            }
            print("守护服务未运行")
            return 1

        case "status":
            let cfg = VoiceConfig.load()
            let ping = IPCClient.send(IPCRequest(cmd: "ping"))
            print("守护服务: \(ping?.ok == true ? "在线 (\(ping?.state ?? "idle"))" : "未运行")")
            print("总开关: \(cfg.enabled ? "开启 (on)" : "关闭 (off)")")
            print("引擎: \(cfg.engine.rawValue)")
            print("Edge-TTS 音色: \(cfg.voice)")
            print("macOS 原生音色: \(cfg.sayVoice)")
            print("HTTP TTS: \(cfg.httpTTSBaseURL) / model=\(cfg.httpTTSModel) / voice=\(cfg.httpTTSVoice) / fmt=\(cfg.httpTTSFormat)")
            print("语速 / 音量 / 音调: \(cfg.rate) / \(cfg.volume) / \(cfg.pitch)")
            print("播报模式: \(cfg.speechMode.rawValue)（最大字数: \(cfg.maxChars)，优先 <spoken>: \(cfg.preferSpokenTag ? "开启" : "关闭")）")
            print("AI 摘要: provider=\(cfg.summaryProvider.rawValue) / Apple端侧=\(SpeechSummarizer.appleFMAvailabilityDescription())")
            print("并发队列: \(cfg.queueBehavior.rawValue)（来源前缀: \(cfg.announceSourcePrefix ? "开启" : "关闭")）")
            print("防打扰: 会议静音=\(cfg.muteDuringMeeting ? "开启" : "关闭") / 仅耳机=\(cfg.headphonesOnly ? "开启" : "关闭") / 前台=\(cfg.foregroundPolicy.rawValue)")
            print("桌面横幅: \(cfg.bannerEnabled ? "开启" : "关闭")（位置: \(cfg.bannerPosition.rawValue)，停留: \(String(format: "%.0fs", cfg.bannerDuration))）")
            print("代理模式: \(cfg.proxyMode.rawValue)（超时: \(String(format: "%.1fs", cfg.synthTimeout))，降级原生: \(cfg.fallbackToSay ? "开启" : "关闭")）")
            print("配置文件: \(VoicePaths.stateURL().path)")
            return 0

        case "engine":
            guard let name = rest.first, let parsed = VoiceEngine(rawValue: name) else {
                fputs("用法: voice-agy engine <edge-tts|macos-say|custom-http>\n", stderr)
                return 2
            }
            var cfg = VoiceConfig.load()
            cfg.engine = parsed
            try? cfg.save()
            notifyDaemonReload()
            print("引擎已切换为: \(cfg.engine.rawValue)（音色: \(cfg.activeVoice)）")
            return 0

        case "voice":
            guard let name = rest.first, !name.isEmpty else {
                fputs("用法: voice-agy voice <音色名称或ID>\n", stderr)
                return 2
            }
            var cfg = VoiceConfig.load()
            switch cfg.engine {
            case .macOSSay:
                cfg.sayVoice = name
                print("macOS 原生音色已切换为: \(cfg.sayVoice)")
            case .edgeTTS:
                cfg.voice = name
                print("Edge-TTS 音色已切换为: \(cfg.voice)")
            case .customHTTP:
                cfg.httpTTSVoice = name
                print("HTTP TTS 音色已切换为: \(cfg.httpTTSVoice)")
            }
            try? cfg.save()
            notifyDaemonReload()
            return 0

        case "rate":
            guard let value = rest.first, ProsodyParser.isValidPercent(value) else {
                fputs("用法: voice-agy rate <+15%|-10%>\n", stderr)
                return 2
            }
            var cfg = VoiceConfig.load()
            cfg.rate = value
            try? cfg.save()
            notifyDaemonReload()
            print("语速已设置为: \(cfg.rate)")
            return 0

        case "volume":
            guard let value = rest.first, ProsodyParser.isValidPercent(value) else {
                fputs("用法: voice-agy volume <+0%|-20%>\n", stderr)
                return 2
            }
            var cfg = VoiceConfig.load()
            cfg.volume = value
            try? cfg.save()
            notifyDaemonReload()
            print("音量已设置为: \(cfg.volume)")
            return 0

        case "pitch":
            guard let value = rest.first, ProsodyParser.isValidHz(value) else {
                fputs("用法: voice-agy pitch <+0Hz|-6Hz>\n", stderr)
                return 2
            }
            var cfg = VoiceConfig.load()
            cfg.pitch = value
            try? cfg.save()
            notifyDaemonReload()
            print("音调已设置为: \(cfg.pitch)")
            return 0

        case "mode":
            guard let name = rest.first, let parsed = SpeechMode(rawValue: name) else {
                fputs("用法: voice-agy mode <ai-summary|summary|lead|full>\n", stderr)
                return 2
            }
            var cfg = VoiceConfig.load()
            cfg.speechMode = parsed
            try? cfg.save()
            notifyDaemonReload()
            print("播报模式已设置为: \(parsed.rawValue)（\(parsed.displayName)）")
            return 0

        case "summary":
            return runSummary(rest)

        case "http-tts":
            return runHTTPTTS(rest)

        case "max-chars":
            guard let raw = rest.first, let count = Int(raw), count >= 0 else {
                fputs("用法: voice-agy max-chars <非负整数>\n", stderr)
                return 2
            }
            var cfg = VoiceConfig.load()
            cfg.maxChars = count
            try? cfg.save()
            notifyDaemonReload()
            print("最大播报字数已设置为: \(cfg.maxChars)")
            return 0

        case "voices":
            return runVoices(refresh: rest.contains("--refresh"))

        case "test":
            var blocking = false
            var respectDND = false
            var sourceArg: String?
            var words: [String] = []
            var idx = 0
            while idx < rest.count {
                let arg = rest[idx]
                if arg == "--blocking" {
                    blocking = true
                } else if arg == "--respect-dnd" {
                    respectDND = true
                } else if arg == "--source", idx + 1 < rest.count {
                    idx += 1
                    sourceArg = rest[idx]
                } else {
                    words.append(arg)
                }
                idx += 1
            }
            let rawText = words.isEmpty
                ? "你好，Antigravity 纯原生 Swift 语音播报已就绪，支持中英文自然混读。"
                : words.joined(separator: " ")
            let cfg = VoiceConfig.load()
            let spoken = TextCleaner.cleanMarkdownForSpeech(rawText, config: cfg)
            print("播报内容: \(spoken)")
            if blocking {
                return speakBlockingSync(spoken, config: cfg)
            }
            if let resp = IPCClient.send(
                IPCRequest(
                    cmd: "speak",
                    text: spoken,
                    rawText: rawText,
                    title: "语音试听",
                    source: sourceArg,
                    eventKind: .test,
                    bypassDND: !respectDND,
                    hasExplicitSpokenTag: cfg.preferSpokenTag && TextCleaner.extractSpokenTag(from: rawText) != nil
                )
            ), resp.ok {
                if let msg = resp.message, msg.hasPrefix("banner_only:") || msg.hasPrefix("silent:") {
                    print("防打扰策略生效: \(msg)")
                }
                return 0
            }
            spawnDetachedPlayback(spoken)
            return 0

        case "queue":
            guard let mode = rest.first, let parsed = QueueBehavior(rawValue: mode) else {
                fputs("用法: voice-agy queue <queue|interrupt>\n", stderr)
                return 2
            }
            var cfg = VoiceConfig.load()
            cfg.queueBehavior = parsed
            try? cfg.save()
            notifyDaemonReload()
            print("并发策略已设置为: \(parsed.rawValue)（\(parsed.displayName)）")
            return 0

        case "banner":
            return runBanner(rest)

        case "dnd":
            return runDND(rest)

        case "bar":
            return runBar(action: rest.first ?? "start")

        case "_speak-detached":
            let data = FileHandle.standardInput.readDataToEndOfFile()
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty else { return 0 }
            let cfg = VoiceConfig.load()
            return speakBlockingSync(text, config: cfg)

        case "help", "-h", "--help":
            printHelp()
            return 0

        default:
            fputs("未知命令: \(command)\n", stderr)
            printHelp()
            return 2
        }
    }

    private static func runHook() -> Int32 {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let cfg = VoiceConfig.load()
        let action = HookHandler.handleEvent(input, config: cfg)

        switch action {
        case .none:
            break
        case .stop:
            _ = IPCClient.send(IPCRequest(cmd: "stop"), timeoutMs: 250)
        case .prewarm:
            _ = IPCClient.send(IPCRequest(cmd: "prewarm"), timeoutMs: 150)
        case .speak(let payload):
            let needsRawText = cfg.speechMode == .aiSummary && !payload.hasExplicitSpokenTag
            let req = IPCRequest(
                cmd: "speak",
                text: payload.cleanedText,
                rawText: needsRawText ? payload.rawText : nil,
                title: payload.title,
                source: payload.source,
                eventKind: payload.eventKind,
                hasExplicitSpokenTag: payload.hasExplicitSpokenTag
            )
            if IPCClient.send(req, timeoutMs: 350)?.ok != true {
                spawnDetachedPlayback(payload.cleanedText)
            }
        }

        // Strict protojson contract: stdout must always be valid JSON.
        fputs("{}\n", stdout)
        fflush(stdout)
        return 0
    }

    private static func runBanner(_ args: [String]) -> Int32 {
        let action = args.first ?? "test"
        switch action {
        case "on":
            var cfg = VoiceConfig.load()
            cfg.bannerEnabled = true
            try? cfg.save()
            notifyDaemonReload()
            print("桌面视觉横幅已开启")
            return 0
        case "off":
            var cfg = VoiceConfig.load()
            cfg.bannerEnabled = false
            try? cfg.save()
            _ = IPCClient.send(IPCRequest(cmd: "banner_dismiss"), timeoutMs: 250)
            notifyDaemonReload()
            print("桌面视觉横幅已关闭")
            return 0
        case "top-right", "top-center":
            guard let pos = BannerPosition(rawValue: action) else { return 2 }
            var cfg = VoiceConfig.load()
            cfg.bannerPosition = pos
            try? cfg.save()
            notifyDaemonReload()
            print("横幅位置已设置为: \(pos.rawValue)（\(pos.displayName)）")
            return 0
        case "test":
            if IPCClient.send(IPCRequest(cmd: "banner_test"), timeoutMs: 400)?.ok == true {
                print("已弹出桌面横幅预览")
                return 0
            }
            fputs("守护服务未运行，请先执行 voice-agy bar 启动菜单栏服务\n", stderr)
            return 1
        case "dismiss":
            _ = IPCClient.send(IPCRequest(cmd: "banner_dismiss"), timeoutMs: 300)
            print("已关闭桌面横幅")
            return 0
        default:
            fputs("用法: voice-agy banner <on|off|test|top-right|top-center|dismiss>\n", stderr)
            return 2
        }
    }

    private static func runDND(_ args: [String]) -> Int32 {
        guard args.count >= 2 else {
            fputs("用法: voice-agy dnd <meeting|headphones|foreground> <on|off|always-speak|banner-only|silent>\n", stderr)
            return 2
        }
        let target = args[0]
        let value = args[1]
        var cfg = VoiceConfig.load()

        switch target {
        case "meeting":
            guard value == "on" || value == "off" else {
                fputs("用法: voice-agy dnd meeting <on|off>\n", stderr)
                return 2
            }
            cfg.muteDuringMeeting = (value == "on")
            try? cfg.save()
            notifyDaemonReload()
            print("会议/麦克风占用静音已\(cfg.muteDuringMeeting ? "开启" : "关闭")")
            return 0
        case "headphones":
            guard value == "on" || value == "off" else {
                fputs("用法: voice-agy dnd headphones <on|off>\n", stderr)
                return 2
            }
            cfg.headphonesOnly = (value == "on")
            try? cfg.save()
            notifyDaemonReload()
            print("仅耳机播报已\(cfg.headphonesOnly ? "开启" : "关闭")")
            return 0
        case "foreground":
            guard let policy = ForegroundPolicy(rawValue: value) else {
                fputs("用法: voice-agy dnd foreground <always-speak|banner-only|silent>\n", stderr)
                return 2
            }
            cfg.foregroundPolicy = policy
            try? cfg.save()
            notifyDaemonReload()
            print("前台窗口策略已设置为: \(policy.rawValue)（\(policy.displayName)）")
            return 0
        default:
            fputs("用法: voice-agy dnd <meeting|headphones|foreground> <值>\n", stderr)
            return 2
        }
    }

    private static func runVoices(refresh: Bool) -> Int32 {
        let cfg = VoiceConfig.load()
        let sem = DispatchSemaphore(value: 0)
        var result: [EdgeVoiceInfo] = []
        var fetchError: Error?

        Task {
            do {
                result = try await EdgeTTS.fetchVoices(proxyMode: cfg.proxyMode, forceRefresh: refresh)
            } catch {
                fetchError = error
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 12.0)

        if let fetchError {
            fputs("拉取 Edge-TTS 音色失败: \(fetchError.localizedDescription)\n", stderr)
            let cached = EdgeTTS.loadCachedVoices()
            print("使用缓存/内置音色 (\(cached.count)):")
            for v in cached.prefix(30) {
                print("  \(v.shortName)\t\(v.displaySubtitle)")
            }
            return 1
        }

        print("共获取 \(result.count) 个 Edge-TTS 音色（已缓存至 \(VoicePaths.voicesCacheURL().path)）")
        for v in result where v.isChinese || v.isMultilingual {
            print("  \(v.shortName)\t\(v.displaySubtitle)")
        }
        return 0
    }

    private static func runHTTPTTS(_ args: [String]) -> Int32 {
        let sub = args.first ?? "status"
        var cfg = VoiceConfig.load()

        switch sub {
        case "status":
            print("服务地址: \(cfg.httpTTSBaseURL)")
            print("规范端点: \(OpenAICompatibleTTS.resolveSpeechURL(from: cfg.httpTTSBaseURL)?.absoluteString ?? "无效")")
            print("模型: \(cfg.httpTTSModel)")
            print("音色: \(cfg.httpTTSVoice)")
            print("格式: \(cfg.httpTTSFormat)")
            print("语速倍率: \(String(format: "%.2fx", OpenAICompatibleTTS.speedMultiplier(fromRatePercent: cfg.rate)))")
            print("Keychain API Key: \(KeychainStore.hasValue(for: .httpTTSAPIKey) ? "已配置" : "未配置")")
            return 0

        case "set":
            var idx = 1
            var updated = false
            while idx < args.count {
                let flag = args[idx]
                if flag == "--url", idx + 1 < args.count {
                    idx += 1
                    cfg.httpTTSBaseURL = args[idx]
                    updated = true
                } else if flag == "--model", idx + 1 < args.count {
                    idx += 1
                    cfg.httpTTSModel = args[idx]
                    updated = true
                } else if flag == "--voice", idx + 1 < args.count {
                    idx += 1
                    cfg.httpTTSVoice = args[idx]
                    updated = true
                } else if flag == "--format", idx + 1 < args.count {
                    idx += 1
                    cfg.httpTTSFormat = VoiceConfig.normalizeHTTPTTSFormat(args[idx])
                    updated = true
                }
                idx += 1
            }
            guard updated else {
                fputs("用法: voice-agy http-tts set --url <URL> --model <M> --voice <V> [--format mp3|wav|aac|flac]\n", stderr)
                return 2
            }
            try? cfg.save()
            notifyDaemonReload()
            print("已更新 HTTP TTS 配置（url=\(cfg.httpTTSBaseURL), model=\(cfg.httpTTSModel), voice=\(cfg.httpTTSVoice), format=\(cfg.httpTTSFormat)）")
            return 0

        case "test":
            let sem = DispatchSemaphore(value: 0)
            var testResult: Result<(latencyMs: Int, byteCount: Int), Error>?
            Task {
                testResult = await OpenAICompatibleTTS.testConnection(config: cfg)
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 8.0)
            switch testResult {
            case .success(let info):
                print("HTTP TTS 连通正常（延迟: \(info.latencyMs)ms，音频大小: \(info.byteCount) bytes）")
                return 0
            case .failure(let error):
                fputs("HTTP TTS 测试失败: \(error.localizedDescription)\n", stderr)
                return 1
            case .none:
                fputs("HTTP TTS 测试超时\n", stderr)
                return 1
            }

        default:
            fputs("用法: voice-agy http-tts <status|set|test>\n", stderr)
            return 2
        }
    }

    private static func runSummary(_ args: [String]) -> Int32 {
        let sub = args.first ?? "status"
        var cfg = VoiceConfig.load()

        switch sub {
        case "status":
            print("优先 <spoken> 标签: \(cfg.preferSpokenTag ? "开启" : "关闭")")
            print("摘要来源: \(cfg.summaryProvider.rawValue)（\(cfg.summaryProvider.displayName)）")
            print("Apple 端侧模型: \(SpeechSummarizer.appleFMAvailabilityDescription())")
            print("兼容 LLM 地址: \(cfg.summaryBaseURL.isEmpty ? "未配置" : cfg.summaryBaseURL)")
            print("兼容 LLM 模型: \(cfg.summaryModel.isEmpty ? "未配置" : cfg.summaryModel)")
            print("摘要超时: \(String(format: "%.1fs", cfg.summaryTimeout))")
            print("Keychain API Key: \(KeychainStore.hasValue(for: .summaryLLMAPIKey) ? "已配置" : "未配置")")
            return 0

        case "provider":
            guard args.count >= 2, let parsed = SummaryProvider(rawValue: args[1]) else {
                fputs("用法: voice-agy summary provider <auto|apple-fm|openai-compat|heuristic>\n", stderr)
                return 2
            }
            cfg.summaryProvider = parsed
            try? cfg.save()
            notifyDaemonReload()
            print("摘要来源已设置为: \(parsed.rawValue)（\(parsed.displayName)）")
            return 0

        case "spoken-tag":
            guard args.count >= 2, args[1] == "on" || args[1] == "off" else {
                fputs("用法: voice-agy summary spoken-tag <on|off>\n", stderr)
                return 2
            }
            cfg.preferSpokenTag = (args[1] == "on")
            try? cfg.save()
            notifyDaemonReload()
            print("优先 <spoken> 标签已\(cfg.preferSpokenTag ? "开启" : "关闭")")
            return 0

        case "llm":
            var idx = 1
            var updated = false
            while idx < args.count {
                let flag = args[idx]
                if flag == "--url", idx + 1 < args.count {
                    idx += 1
                    cfg.summaryBaseURL = args[idx]
                    updated = true
                } else if flag == "--model", idx + 1 < args.count {
                    idx += 1
                    cfg.summaryModel = args[idx]
                    updated = true
                } else if flag == "--timeout", idx + 1 < args.count, let t = Double(args[idx + 1]) {
                    idx += 1
                    cfg.summaryTimeout = VoiceConfig.clampSummaryTimeout(t)
                    updated = true
                }
                idx += 1
            }
            guard updated else {
                fputs("用法: voice-agy summary llm --url <URL> --model <MODEL> [--timeout <SEC>]\n", stderr)
                return 2
            }
            try? cfg.save()
            notifyDaemonReload()
            print("已更新兼容 LLM 摘要配置（地址: \(cfg.summaryBaseURL)，模型: \(cfg.summaryModel)，超时: \(String(format: "%.1fs", cfg.summaryTimeout))）")
            return 0

        default:
            fputs("用法: voice-agy summary <status|provider|spoken-tag|llm>\n", stderr)
            return 2
        }
    }

    private static func runBar(action: String) -> Int32 {
        switch action {
        case "stop":
            if let resp = IPCClient.send(IPCRequest(cmd: "quit"), timeoutMs: 400), resp.ok {
                if let msg = resp.message,
                   msg.hasPrefix("quitting:"),
                   let pid = Int32(msg.dropFirst("quitting:".count)),
                   pid > 0 {
                    waitForProcessExit(pid: pid, timeoutMs: 1200)
                }
                print("已关闭 VoiceAgy 菜单栏图标")
                return 0
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            proc.arguments = ["-x", "VoiceAgy"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
            proc.waitUntilExit()
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let selfPID = ProcessInfo.processInfo.processIdentifier
            for line in output.split(whereSeparator: \.isNewline) {
                if let pid = Int32(line.trimmingCharacters(in: .whitespaces)), pid != selfPID {
                    kill(pid, SIGTERM)
                    waitForProcessExit(pid: pid, timeoutMs: 800)
                }
            }
            print("已关闭 VoiceAgy 菜单栏图标")
            return 0
        case "start":
            if IPCClient.send(IPCRequest(cmd: "ping"))?.ok == true {
                print("VoiceAgy 菜单栏图标已在运行")
                return 0
            }
            let appURL = resolveAppBundleURL()
            guard let appURL else {
                fputs("未找到 VoiceAgy.app，请先运行 ./scripts/build_app.sh 编译\n", stderr)
                return 1
            }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = ["-g", appURL.path]
            try? proc.run()
            proc.waitUntilExit()
            print("已启动 VoiceAgy 菜单栏图标")
            return 0
        default:
            fputs("用法: voice-agy bar [start|stop]\n", stderr)
            return 2
        }
    }

    private static func resolveAppBundleURL() -> URL? {
        let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        // .../VoiceAgy.app/Contents/MacOS/VoiceAgy
        let candidate = exeURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        if candidate.pathExtension == "app" && FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        let cwdCandidate = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("dist/VoiceAgy.app")
        if FileManager.default.fileExists(atPath: cwdCandidate.path) {
            return cwdCandidate
        }
        return nil
    }

    private static func spawnDetachedPlayback(_ text: String) {
        let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let proc = Process()
        proc.executableURL = exeURL
        proc.arguments = ["_speak-detached"]
        let pipe = Pipe()
        proc.standardInput = pipe
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            if let data = text.data(using: .utf8) {
                try? pipe.fileHandleForWriting.write(contentsOf: data)
            }
            try? pipe.fileHandleForWriting.close()
        } catch {
            VoicePaths.logError("启动后台播报失败: \(error.localizedDescription)")
        }
    }

    private static func waitForProcessExit(pid: Int32, timeoutMs: Int) {
        let kq = kqueue()
        guard kq >= 0 else { return }
        defer { close(kq) }
        var change = kevent(
            ident: UInt(pid),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ONESHOT),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: nil
        )
        var event = kevent()
        var ts = timespec(tv_sec: timeoutMs / 1000, tv_nsec: (timeoutMs % 1000) * 1_000_000)
        _ = kevent(kq, &change, 1, &event, 1, &ts)
    }

    private static func speakBlockingSync(_ text: String, config: VoiceConfig) -> Int32 {
        let mainRunLoop = CFRunLoopGetMain()
        var errMsg = ""
        let finished = LockBox(false)
        Task { @MainActor in
            let engine = SpeechEngine()
            await engine.speakAndWait(text, config: config)
            errMsg = engine.lastError
            finished.set(true)
            CFRunLoopStop(mainRunLoop)
        }
        while !finished.get() {
            CFRunLoopRun()
        }
        if !errMsg.isEmpty {
            fputs("播报警告: \(errMsg)\n", stderr)
            return config.fallbackToSay ? 0 : 1
        }
        return 0
    }

    private final class LockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ value: Bool) { self.value = value }
        func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set(_ v: Bool) { lock.lock(); value = v; lock.unlock() }
    }

    private static func notifyDaemonReload() {
        _ = IPCClient.send(IPCRequest(cmd: "reload"), timeoutMs: 250)
    }

    private static func printHelp() {
        print("""
        voice-agy — 纯原生 Swift Antigravity 语音播报与菜单栏控制中心

        用法:
          voice-agy                       启动菜单栏常驻控制中心
          voice-agy on | off              开启 / 关闭自动播报
          voice-agy stop | skip | pause | replay 停止 / 跳过下一条 / 暂停继续 / 重播上一条
          voice-agy status                查看运行状态与当前配置
          voice-agy engine <name>         切换引擎 (edge-tts | macos-say | custom-http)
          voice-agy http-tts <action>     HTTP TTS (status | set | test)
          voice-agy voice <id>            切换当前引擎音色
          voice-agy rate <+15%>           设置语速
          voice-agy volume <+0%>          设置音量
          voice-agy pitch <+0Hz>          设置音调
          voice-agy mode <mode>           播报模式 (ai-summary | summary | lead | full)
          voice-agy summary <action>      AI 摘要 (status | provider | spoken-tag | llm)
          voice-agy queue <mode>          并发策略 (queue | interrupt)
          voice-agy banner <action>       桌面横幅 (on | off | test | top-right | top-center | dismiss)
          voice-agy dnd <key> <val>       防打扰 (meeting|headphones on|off; foreground always-speak|banner-only|silent)
          voice-agy max-chars <N>         设置最大字数 (0 表示不限)
          voice-agy voices [--refresh]    查看 / 刷新 Edge-TTS 全量音色
          voice-agy test [--blocking] [--respect-dnd] [--source 名] [文本] 试听语音
          voice-agy bar [start|stop]      启动 / 关闭菜单栏图标
          voice-agy hook                  Antigravity Hook 入口 (stdin/stdout JSON)
        """)
    }
}
