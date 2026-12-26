import AppKit
import Foundation
import VoiceAgyCore

enum CLI {
    private static let knownCommands: Set<String> = [
        "hook", "on", "off", "stop", "pause", "replay", "status",
        "engine", "voice", "rate", "volume", "pitch", "mode",
        "max-chars", "voices", "test", "bar", "help", "-h", "--help",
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
            print("语速 / 音量 / 音调: \(cfg.rate) / \(cfg.volume) / \(cfg.pitch)")
            print("播报模式: \(cfg.speechMode.rawValue)（最大字数: \(cfg.maxChars)）")
            print("代理模式: \(cfg.proxyMode.rawValue)（超时: \(String(format: "%.1fs", cfg.synthTimeout))，降级原生: \(cfg.fallbackToSay ? "开启" : "关闭")）")
            print("配置文件: \(VoicePaths.stateURL().path)")
            return 0

        case "engine":
            guard let name = rest.first, let parsed = VoiceEngine(rawValue: name) else {
                fputs("用法: voice-agy engine <edge-tts|macos-say>\n", stderr)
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
            if cfg.engine == .macOSSay {
                cfg.sayVoice = name
                print("macOS 原生音色已切换为: \(cfg.sayVoice)")
            } else {
                cfg.voice = name
                print("Edge-TTS 音色已切换为: \(cfg.voice)")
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
                fputs("用法: voice-agy mode <summary|lead|full>\n", stderr)
                return 2
            }
            var cfg = VoiceConfig.load()
            cfg.speechMode = parsed
            try? cfg.save()
            notifyDaemonReload()
            print("播报模式已设置为: \(parsed.rawValue)（\(parsed.displayName)）")
            return 0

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
            let blocking = rest.contains("--blocking")
            let words = rest.filter { $0 != "--blocking" }
            let rawText = words.isEmpty
                ? "你好，Antigravity 纯原生 Swift 语音播报已就绪，支持中英文自然混读。"
                : words.joined(separator: " ")
            let cfg = VoiceConfig.load()
            let spoken = TextCleaner.cleanMarkdownForSpeech(rawText, config: cfg)
            print("播报内容: \(spoken)")
            if blocking {
                return speakBlockingSync(spoken, config: cfg)
            }
            if IPCClient.send(IPCRequest(cmd: "speak", text: spoken))?.ok == true {
                return 0
            }
            spawnDetachedPlayback(spoken)
            return 0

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
        let action = HookHandler.handlePayload(input, config: cfg)

        switch action {
        case .none:
            break
        case .stop:
            _ = IPCClient.send(IPCRequest(cmd: "stop"), timeoutMs: 250)
        case .speak(let text):
            if IPCClient.send(IPCRequest(cmd: "speak", text: text), timeoutMs: 350)?.ok != true {
                spawnDetachedPlayback(text)
            }
        }

        // Strict protojson contract: stdout must always be valid JSON.
        fputs("{}\n", stdout)
        fflush(stdout)
        return 0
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

    private static func runBar(action: String) -> Int32 {
        switch action {
        case "stop":
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            proc.arguments = ["-x", "VoiceAgy"]
            try? proc.run()
            proc.waitUntilExit()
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

    private static func speakBlockingSync(_ text: String, config: VoiceConfig) -> Int32 {
        let done = DispatchSemaphore(value: 0)
        var errMsg = ""
        Task { @MainActor in
            let engine = SpeechEngine()
            await engine.speakAndWait(text, config: config)
            errMsg = engine.lastError
            done.signal()
        }
        while done.wait(timeout: .now() + 0.02) == .timedOut {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        if !errMsg.isEmpty {
            fputs("播报警告: \(errMsg)\n", stderr)
            return config.fallbackToSay ? 0 : 1
        }
        return 0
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
          voice-agy stop | pause | replay 停止 / 暂停继续 / 重播上一条
          voice-agy status                查看运行状态与当前配置
          voice-agy engine <name>         切换引擎 (edge-tts | macos-say)
          voice-agy voice <id>            切换当前引擎音色
          voice-agy rate <+15%>           设置语速
          voice-agy volume <+0%>          设置音量
          voice-agy pitch <+0Hz>          设置音调
          voice-agy mode <mode>           播报模式 (summary | lead | full)
          voice-agy max-chars <N>         设置最大字数 (0 表示不限)
          voice-agy voices [--refresh]    查看 / 刷新 Edge-TTS 全量音色
          voice-agy test [--blocking] [文本] 试听语音
          voice-agy bar [start|stop]      启动 / 关闭菜单栏图标
          voice-agy hook                  Antigravity Hook 入口 (stdin/stdout JSON)
        """)
    }
}
