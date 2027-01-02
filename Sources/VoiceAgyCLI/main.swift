import Darwin
import Foundation
import VoiceAgyHookCore

let args = filterUserArguments(Array(CommandLine.arguments.dropFirst()))
exit(runCLI(args))

private func filterUserArguments(_ rawArgs: [String]) -> [String] {
    var result: [String] = []
    result.reserveCapacity(rawArgs.count)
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

private func runCLI(_ args: [String]) -> Int32 {
    guard let command = args.first else {
        return execSiblingApp(args: [])
    }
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

    case "summary":
        let sub = rest.first ?? "status"
        if sub == "status" {
            return execSiblingApp(args: args)
        }
        return runSummaryMutation(sub: sub, args: rest)

    case "http-tts":
        let sub = rest.first ?? "status"
        if sub == "set" {
            return runHTTPTTSSet(rest)
        }
        return execSiblingApp(args: args)

    case "test":
        if rest.contains("--blocking") {
            return execSiblingApp(args: args)
        }
        return runTestNonBlocking(rest)

    case "bar":
        return runBar(action: rest.first ?? "start")

    case "status", "voices", "_speak-detached":
        return execSiblingApp(args: args)

    case "help", "-h", "--help":
        printHelp()
        return 0

    default:
        fputs("未知命令: \(command)\n", stderr)
        printHelp()
        return 2
    }
}

private func runHook() -> Int32 {
    let input = readAllStdin()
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

private func readAllStdin() -> Data {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16384)
    while true {
        let n = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
        if n > 0 {
            data.append(buffer, count: n)
        } else if n < 0 && errno == EINTR {
            continue
        } else {
            break
        }
    }
    return data
}

private func runTestNonBlocking(_ rest: [String]) -> Int32 {
    var respectDND = false
    var sourceArg: String?
    var words: [String] = []
    var idx = 0
    while idx < rest.count {
        let arg = rest[idx]
        if arg == "--respect-dnd" {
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
    let analysis = TextCleaner.analyzeForSpeech(rawText, config: cfg)
    let spoken = analysis.cleanedText
    print("播报内容: \(spoken)")

    let needsRawText = cfg.speechMode == .aiSummary && !analysis.hasExplicitSpokenTag
    if let resp = IPCClient.send(
        IPCRequest(
            cmd: "speak",
            text: spoken,
            rawText: needsRawText ? rawText : nil,
            title: "语音试听",
            source: sourceArg,
            eventKind: .test,
            bypassDND: !respectDND,
            hasExplicitSpokenTag: analysis.hasExplicitSpokenTag
        )
    ), resp.ok {
        if let msg = resp.message, msg.hasPrefix("banner_only:") || msg.hasPrefix("silent:") {
            print("防打扰策略生效: \(msg)")
        }
        return 0
    }
    spawnDetachedPlayback(spoken)
    return 0
}

private func runBanner(_ args: [String]) -> Int32 {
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

private func runDND(_ args: [String]) -> Int32 {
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

private func runHTTPTTSSet(_ args: [String]) -> Int32 {
    var cfg = VoiceConfig.load()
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
}

private func runSummaryMutation(sub: String, args: [String]) -> Int32 {
    var cfg = VoiceConfig.load()
    switch sub {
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

private func runBar(action: String) -> Int32 {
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
        guard let appURL = resolveAppBundleURL() else {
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

private func waitForProcessExit(pid: Int32, timeoutMs: Int) {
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

private func resolveSiblingAppBinaryURL() -> URL? {
    let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let sibling = exeURL.deletingLastPathComponent().appendingPathComponent("VoiceAgy")
    if FileManager.default.isExecutableFile(atPath: sibling.path) {
        return sibling
    }
    let cwdCandidate = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("dist/VoiceAgy.app/Contents/MacOS/VoiceAgy")
    if FileManager.default.isExecutableFile(atPath: cwdCandidate.path) {
        return cwdCandidate
    }
    return nil
}

private func resolveAppBundleURL() -> URL? {
    let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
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

private func execSiblingApp(args: [String]) -> Int32 {
    guard let appBin = resolveSiblingAppBinaryURL() else {
        fputs("未找到 VoiceAgy 主程序，请先运行 ./scripts/build_app.sh 编译\n", stderr)
        return 1
    }
    var argv: [UnsafeMutablePointer<CChar>?] = [strdup(appBin.path)]
    for arg in args {
        argv.append(strdup(arg))
    }
    argv.append(nil)
    defer {
        for ptr in argv {
            if let ptr { free(ptr) }
        }
    }
    execv(appBin.path, argv)
    fputs("启动 VoiceAgy 失败: \(String(cString: strerror(errno)))\n", stderr)
    return 1
}

private func spawnDetachedPlayback(_ text: String) {
    guard let appBin = resolveSiblingAppBinaryURL() else {
        VoicePaths.logError("启动后台播报失败: 未找到 VoiceAgy 主程序")
        return
    }
    let proc = Process()
    proc.executableURL = appBin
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

private func notifyDaemonReload() {
    _ = IPCClient.send(IPCRequest(cmd: "reload"), timeoutMs: 250)
}

private func printHelp() {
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
