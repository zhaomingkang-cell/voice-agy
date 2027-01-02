import AppKit
import Foundation
import SwiftUI
import VoiceAgyCore

@MainActor
final class AppStore: ObservableObject {
    @Published var config: VoiceConfig
    @Published var edgeVoices: [EdgeVoiceInfo] {
        didSet { recomputeFilteredEdgeVoices() }
    }
    @Published var systemVoices: [SystemVoiceInfo] = [] {
        didSet { recomputeFilteredSystemVoices() }
    }
    @Published private(set) var filteredEdgeVoices: [EdgeVoiceInfo] = []
    @Published private(set) var filteredSystemVoices: [SystemVoiceInfo] = []
    @Published var launchAtLogin: Bool
    @Published var isLoadingVoices: Bool = false
    @Published var statusNote: String = ""
    @Published var activeTab: PanelTab = .control
    @Published var voiceSearch: String = "" {
        didSet {
            guard oldValue != voiceSearch else { return }
            recomputeFilteredEdgeVoices()
            recomputeFilteredSystemVoices()
        }
    }
    @Published var voiceFilter: VoiceFilter = .chinese {
        didSet {
            guard oldValue != voiceFilter else { return }
            recomputeFilteredEdgeVoices()
            recomputeFilteredSystemVoices()
        }
    }
    @Published var summaryAPIKeyInput: String = ""
    @Published var hasSummaryAPIKey: Bool = KeychainStore.hasValue(for: .summaryLLMAPIKey)
    @Published var httpTTSAPIKeyInput: String = ""
    @Published var hasHTTPTTSAPIKey: Bool = KeychainStore.hasValue(for: .httpTTSAPIKey)
    @Published var isTestingHTTPTTS: Bool = false

    let engine = SpeechEngine()
    let bannerManager = BannerManager()
    let audioMonitor = AudioEnvironmentMonitor()

    @Published var lastBannerPayload: BannerPayload?
    private var ipcServer: IPCServer?
    private var lastConfigSignature: VoiceConfig.FileStatSignature?
    private var pendingSaveTask: Task<Void, Never>?
    private var isConfigDirty = false
    private let launchAgentURL: URL
    private let appExecutablePath: String

    enum PanelTab: String, CaseIterable {
        case control = "控制"
        case settings = "设置"
    }

    enum VoiceFilter: String, CaseIterable {
        case chinese = "中文"
        case multilingual = "多语言"
        case english = "英文"
        case favorites = "收藏"
        case all = "全部"
    }

    init() {
        let loaded = VoiceConfig.load()
        self.config = loaded
        self.lastConfigSignature = VoiceConfig.fileSignature()
        self.edgeVoices = EdgeTTS.loadCachedVoices()

        let home = FileManager.default.homeDirectoryForCurrentUser
        self.launchAgentURL = home.appendingPathComponent("Library/LaunchAgents/com.voice-agy.menubar.plist")
        self.appExecutablePath = Bundle.main.executablePath
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        self.launchAtLogin = FileManager.default.fileExists(atPath: launchAgentURL.path)

        recomputeFilteredEdgeVoices()
        recomputeFilteredSystemVoices()

        engine.onItemStarted = { [weak self] item in
            self?.showBannerIfEnabled(for: item, mutedReason: nil)
        }

        audioMonitor.start()
        startIPCServer()

        // Scan system voices off MainActor to avoid 46ms launch freeze.
        Task.detached(priority: .utility) {
            let voices = SpeechEngine.availableSystemVoices()
            await MainActor.run { [weak self] in
                self?.systemVoices = voices
            }
        }

        Task { [weak self] in
            await self?.refreshEdgeVoices(force: false)
        }
    }

    deinit {
        pendingSaveTask?.cancel()
        audioMonitor.stop()
        ipcServer?.stop()
    }

    private func recomputeFilteredEdgeVoices() {
        let query = voiceSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let favorites = Set(config.favoriteVoices)
        filteredEdgeVoices = edgeVoices.filter { voice in
            let matchesFilter: Bool = {
                switch voiceFilter {
                case .chinese: return voice.isChinese
                case .multilingual: return voice.isMultilingual
                case .english: return voice.isEnglish
                case .favorites: return favorites.contains(voice.shortName)
                case .all: return true
                }
            }()
            guard matchesFilter else { return false }
            if query.isEmpty { return true }
            return voice.shortName.lowercased().contains(query)
                || voice.displaySubtitle.lowercased().contains(query)
                || voice.friendlyName.lowercased().contains(query)
        }
    }

    private func recomputeFilteredSystemVoices() {
        let query = voiceSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let favorites = Set(config.favoriteVoices)
        filteredSystemVoices = systemVoices.filter { voice in
            let matchesFilter: Bool = {
                switch voiceFilter {
                case .chinese: return voice.isChinese
                case .multilingual: return true
                case .english: return voice.isEnglish
                case .favorites: return favorites.contains(voice.identifier)
                case .all: return true
                }
            }()
            guard matchesFilter else { return false }
            if query.isEmpty { return true }
            return voice.name.lowercased().contains(query)
                || voice.language.lowercased().contains(query)
                || voice.qualityLabel.lowercased().contains(query)
        }
    }

    @discardableResult
    func reloadConfigIfChanged() -> Bool {
        guard !isConfigDirty else { return false }
        let currentSig = VoiceConfig.fileSignature()
        if currentSig == lastConfigSignature {
            return false
        }
        let previousFavorites = config.favoriteVoices
        let previousEnabled = config.enabled
        let previousEngine = config.engine
        config = VoiceConfig.load()
        lastConfigSignature = currentSig
        if config.favoriteVoices != previousFavorites {
            recomputeFilteredEdgeVoices()
            recomputeFilteredSystemVoices()
        }
        if (previousEnabled && !config.enabled) || (previousEngine == .edgeTTS && config.engine != .edgeTTS) {
            Task { await EdgeTTS.invalidatePool() }
        }
        return true
    }

    private func startIPCServer() {
        let server = IPCServer { [weak self] request in
            guard let self else {
                return IPCResponse(ok: false, message: "服务已停止")
            }
            return await self.handleIPC(request)
        }
        do {
            try server.start()
            self.ipcServer = server
        } catch {
            statusNote = "IPC 启动失败: \(error.localizedDescription)"
            VoicePaths.logError("IPC 启动失败: \(error.localizedDescription)")
        }
    }

    private func handleIPC(_ request: IPCRequest) async -> IPCResponse {
        switch request.cmd {
        case "ping":
            return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "pong")

        case "status":
            let stateText = engine.playbackState.rawValue
            let msg = "\(config.engine.rawValue)|\(config.activeVoice)|\(config.rate)|\(config.enabled ? "on" : "off")"
            return IPCResponse(ok: true, state: stateText, message: msg)

        case "reload":
            reloadConfigIfChanged()
            return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "reloaded")

        case "prewarm":
            reloadConfigIfChanged()
            if config.enabled && config.engine == .edgeTTS {
                let mode = config.proxyMode
                Task { await EdgeTTS.warmUp(proxyMode: mode) }
                return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "warming")
            }
            return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "skipped")

        case "speak":
            reloadConfigIfChanged()
            guard config.enabled else {
                return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "disabled")
            }
            guard let text = request.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return IPCResponse(ok: false, message: "文本为空")
            }
            let kind = request.eventKind ?? .custom
            let title = request.title ?? Self.defaultTitle(for: kind)
            let item = SpeechQueueItem(
                text: text,
                title: title,
                source: request.source,
                eventKind: kind
            )
            // ~10ns event-driven snapshot read (zero Mach RPCs).
            let snapshot = audioMonitor.currentSnapshot(targetBundleIDs: config.foregroundBundleIDs)
            let decision = ScenePolicyEvaluator.evaluate(
                snapshot: snapshot,
                config: config,
                bypassDND: request.bypassDND ?? false
            )
            if case .silent(let reason) = decision {
                engine.recordHistory(item.text)
                statusNote = "已静默跳过（\(reason)）"
                return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "silent:\(reason)")
            }

            let shouldSummarizeAsync = config.speechMode == .aiSummary
                && request.hasExplicitSpokenTag != true
                && (kind == .reply || kind == .test)
                && (request.rawText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)

            if shouldSummarizeAsync, let rawText = request.rawText {
                let capturedConfig = config
                statusNote = "正在提炼口语摘要..."
                let events = SpeechSummarizer.summarizeStream(
                    rawText: rawText,
                    fallbackCleanedText: text,
                    config: capturedConfig
                )
                switch decision {
                case .speakAndBanner:
                    engine.playStreamingSentences(
                        item: item,
                        events: events,
                        config: capturedConfig
                    ) { [weak self] result in
                        guard let self else { return }
                        if let note = result.fallbackNote, !note.isEmpty {
                            self.statusNote = "摘要已降级(\(result.tier.rawValue)): \(note)"
                        } else {
                            self.statusNote = "摘要完成 (\(result.tier.rawValue))"
                        }
                    }
                    return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "summarizing")

                case .bannerOnly(let reason):
                    Task { @MainActor [weak self] in
                        var finalResult: SummaryResult?
                        for await ev in events {
                            if case .completed(let res) = ev {
                                finalResult = res
                            }
                        }
                        guard let self, let res = finalResult else { return }
                        let finalText = res.text.isEmpty ? text : res.text
                        let finalItem = SpeechQueueItem(
                            id: item.id,
                            text: finalText,
                            title: item.title,
                            source: item.source,
                            eventKind: item.eventKind,
                            createdAt: item.createdAt
                        )
                        self.deliverItem(finalItem, decision: decision, config: capturedConfig)
                    }
                    return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "banner_only:\(reason)")

                case .silent:
                    return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "silent")
                }
            }

            let deliveryMessage = deliverItem(item, decision: decision, config: config)
            return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: deliveryMessage)

        case "stop":
            engine.stop()
            bannerManager.dismiss()
            if config.enabled && config.engine == .edgeTTS {
                let mode = config.proxyMode
                Task { await EdgeTTS.warmUp(proxyMode: mode) }
            }
            return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "stopped")

        case "quit":
            let pid = ProcessInfo.processInfo.processIdentifier
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(60))
                self?.quitApp()
            }
            return IPCResponse(ok: true, state: "stopping", message: "quitting:\(pid)")

        case "skip":
            reloadConfigIfChanged()
            engine.skipCurrent(config: config)
            return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "skipped")

        case "clear_queue":
            engine.clearQueue()
            return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "queue_cleared")

        case "banner_test":
            reloadConfigIfChanged()
            previewBanner()
            return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "banner_shown")

        case "banner_dismiss":
            bannerManager.dismiss()
            return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "banner_dismissed")

        case "pause":
            engine.togglePause()
            return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: engine.playbackState.rawValue)

        case "replay":
            reloadConfigIfChanged()
            engine.replay(index: 0, config: config)
            return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "replaying")

        default:
            return IPCResponse(ok: false, message: "未知命令: \(request.cmd)")
        }
    }

    private static func defaultTitle(for kind: SpeechEventKind) -> String {
        switch kind {
        case .reply: return "回复完成"
        case .question: return "需要你确认"
        case .error: return "任务出错"
        case .limit: return "任务达上限"
        case .test: return "语音试听"
        case .custom: return "语音播报"
        }
    }

    @discardableResult
    private func deliverItem(
        _ item: SpeechQueueItem,
        decision: SceneDecision,
        config: VoiceConfig
    ) -> String {
        switch decision {
        case .speakAndBanner:
            engine.enqueue(item, config: config)
            return "queued"
        case .bannerOnly(let reason):
            engine.recordHistory(item.text)
            showBanner(
                BannerPayload(
                    title: item.title,
                    text: item.text,
                    source: item.source,
                    eventKind: item.eventKind,
                    mutedReason: reason
                )
            )
            statusNote = "已静音（\(reason)）· 已弹横幅"
            return "banner_only:\(reason)"
        case .silent(let reason):
            engine.recordHistory(item.text)
            statusNote = "已静默跳过（\(reason)）"
            return "silent:\(reason)"
        }
    }

    func updateConfig(_ mutate: (inout VoiceConfig) -> Void, debounceSave: Bool = false) {
        let prevEngine = config.engine
        let prevEnabled = config.enabled
        let prevFavorites = config.favoriteVoices

        mutate(&config)
        config.synthTimeout = VoiceConfig.clampTimeout(config.synthTimeout)
        config.bannerDuration = VoiceConfig.clampBannerDuration(config.bannerDuration)
        config.summaryTimeout = VoiceConfig.clampSummaryTimeout(config.summaryTimeout)
        config.httpTTSFormat = VoiceConfig.normalizeHTTPTTSFormat(config.httpTTSFormat)

        if config.favoriteVoices != prevFavorites {
            recomputeFilteredEdgeVoices()
            recomputeFilteredSystemVoices()
        }
        if (prevEnabled && !config.enabled) || (prevEngine == .edgeTTS && config.engine != .edgeTTS) {
            Task { await EdgeTTS.invalidatePool() }
        }

        if debounceSave {
            isConfigDirty = true
            pendingSaveTask?.cancel()
            pendingSaveTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, !Task.isCancelled else { return }
                self.saveConfig()
            }
        } else {
            saveConfig()
        }
    }

    func flushConfigSave() {
        guard isConfigDirty else { return }
        saveConfig()
    }

    func saveHTTPTTSAPIKey(_ raw: String) {
        do {
            try KeychainStore.save(raw, for: .httpTTSAPIKey)
            hasHTTPTTSAPIKey = KeychainStore.hasValue(for: .httpTTSAPIKey)
            httpTTSAPIKeyInput = ""
            statusNote = hasHTTPTTSAPIKey ? "HTTP TTS API Key 已存入 Keychain" : "已清除 HTTP TTS API Key"
        } catch {
            statusNote = "保存 Keychain 失败: \(error.localizedDescription)"
        }
    }

    func clearHTTPTTSAPIKey() {
        KeychainStore.delete(.httpTTSAPIKey)
        hasHTTPTTSAPIKey = false
        httpTTSAPIKeyInput = ""
        statusNote = "已清除 HTTP TTS API Key"
    }

    func applyHTTPTTSPreset(_ preset: HTTPTTSPreset) {
        updateConfig { cfg in
            cfg.httpTTSBaseURL = preset.baseURL
            cfg.httpTTSModel = preset.model
            cfg.httpTTSVoice = preset.voice
            cfg.httpTTSFormat = preset.format
        }
        statusNote = "已填充预设: \(preset.name)"
    }

    func testHTTPTTSConnection() async {
        guard !isTestingHTTPTTS else { return }
        isTestingHTTPTTS = true
        defer { isTestingHTTPTTS = false }
        saveConfig()
        let result = await OpenAICompatibleTTS.testConnection(config: config)
        switch result {
        case .success(let info):
            let kb = String(format: "%.1f KB", Double(info.byteCount) / 1024.0)
            statusNote = "HTTP TTS 连通正常（\(info.latencyMs)ms · \(kb)）"
        case .failure(let error):
            statusNote = "HTTP TTS 测试失败: \(error.localizedDescription)"
        }
    }

    func saveSummaryAPIKey(_ raw: String) {
        do {
            try KeychainStore.save(raw, for: .summaryLLMAPIKey)
            hasSummaryAPIKey = KeychainStore.hasValue(for: .summaryLLMAPIKey)
            summaryAPIKeyInput = ""
            statusNote = hasSummaryAPIKey ? "摘要 API Key 已存入 Keychain" : "已清除摘要 API Key"
        } catch {
            statusNote = "保存 Keychain 失败: \(error.localizedDescription)"
        }
    }

    func clearSummaryAPIKey() {
        KeychainStore.delete(.summaryLLMAPIKey)
        hasSummaryAPIKey = false
        summaryAPIKeyInput = ""
        statusNote = "已清除摘要 API Key"
    }

    func saveConfig() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        isConfigDirty = false
        do {
            try config.save()
            lastConfigSignature = VoiceConfig.fileSignature()
        } catch {
            statusNote = "保存配置失败"
            VoicePaths.logError("保存配置失败: \(error.localizedDescription)")
        }
    }

    func setEnabled(_ enabled: Bool) {
        updateConfig { $0.enabled = enabled }
        if !enabled {
            engine.stop()
        }
    }

    func toggleFavorite(_ voiceID: String) {
        updateConfig { cfg in
            if let idx = cfg.favoriteVoices.firstIndex(of: voiceID) {
                cfg.favoriteVoices.remove(at: idx)
            } else {
                cfg.favoriteVoices.append(voiceID)
            }
        }
    }

    func isFavorite(_ voiceID: String) -> Bool {
        config.favoriteVoices.contains(voiceID)
    }

    func testPlayback() {
        saveConfig()
        let sample = "你好，这是 Voice AGY 语音播报试听，当前语速 \(config.rate)，支持中英文自然混读。"
        let item = SpeechQueueItem(
            text: sample,
            title: "语音试听",
            source: "voice-agy",
            eventKind: .test
        )
        engine.enqueue(item, config: config)
        switch config.engine {
        case .edgeTTS:
            statusNote = "正在合成 Edge-TTS 试听..."
        case .macOSSay:
            statusNote = "正在播报系统语音试听..."
        case .customHTTP:
            statusNote = "正在请求 HTTP TTS 试听..."
        }
    }

    func replayHistory(index: Int = 0) {
        guard !engine.recentHistory.isEmpty || !engine.lastSpokenText.isEmpty else {
            statusNote = "暂无可重播的记录"
            return
        }
        engine.replay(index: index, config: config)
        statusNote = "正在重播上一条"
    }

    func skipCurrent() {
        engine.skipCurrent(config: config)
        statusNote = engine.pendingQueue.isEmpty ? "已跳过当前播报" : "已切换至下一条"
    }

    func previewBanner() {
        let payload = BannerPayload(
            title: "回复完成",
            text: "桌面视觉横幅预览：悬停可暂停自动消失，点击右侧按钮可一键切回 Antigravity。",
            source: "voice-agy",
            eventKind: .reply,
            mutedReason: nil
        )
        showBanner(payload)
        statusNote = "已弹出横幅预览"
    }

    func showBannerIfEnabled(for item: SpeechQueueItem, mutedReason: String?) {
        guard config.bannerEnabled else { return }
        showBanner(
            BannerPayload(
                title: item.title,
                text: item.text,
                source: item.source,
                eventKind: item.eventKind,
                mutedReason: mutedReason
            )
        )
    }

    private func showBanner(_ payload: BannerPayload) {
        lastBannerPayload = payload
        let view = AnyView(
            BannerCardView(
                payload: payload,
                engine: engine,
                onTogglePause: { [weak self] in self?.engine.togglePause() },
                onStop: { [weak self] in
                    self?.engine.stop()
                    self?.bannerManager.dismiss()
                },
                onSkip: { [weak self] in self?.skipCurrent() },
                onReplay: { [weak self] in self?.replayFromBanner(payload) },
                onFocusApp: { [weak self] in self?.focusAntigravity() },
                onDismiss: { [weak self] in self?.bannerManager.dismiss() },
                onHoverChange: { [weak self] hovering in self?.bannerManager.setHovering(hovering) }
            )
        )
        bannerManager.show(
            payload,
            position: config.bannerPosition,
            duration: config.bannerDuration,
            contentView: view
        )
    }

    func replayFromBanner(_ payload: BannerPayload) {
        let item = SpeechQueueItem(
            text: payload.text,
            title: payload.title,
            source: payload.source,
            eventKind: payload.eventKind
        )
        var immediateConfig = config
        immediateConfig.queueBehavior = .interrupt
        engine.enqueue(item, config: immediateConfig, recordHistory: false)
    }

    func focusAntigravity() {
        for bundleID in config.foregroundBundleIDs {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                app.activate(options: [.activateAllWindows])
                bannerManager.dismiss()
                return
            }
        }
        statusNote = "未找到运行中的 Antigravity 窗口"
    }

    func refreshEdgeVoices(force: Bool) async {
        guard !isLoadingVoices else { return }
        isLoadingVoices = true
        defer { isLoadingVoices = false }
        do {
            let voices = try await EdgeTTS.fetchVoices(
                proxyMode: config.proxyMode,
                forceRefresh: force
            )
            if !voices.isEmpty {
                edgeVoices = voices
                if force {
                    statusNote = "已更新 \(voices.count) 个 Edge 音色"
                }
            }
        } catch {
            if force {
                statusNote = "拉取音色失败: \(error.localizedDescription)"
            }
        }
    }

    func refreshSystemVoices() {
        Task.detached(priority: .userInitiated) {
            let voices = SpeechEngine.availableSystemVoices()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.systemVoices = voices
                self.statusNote = "已扫描 \(voices.count) 个系统语音"
            }
        }
    }

    func openSystemVoiceSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?Captioning",
            "x-apple.systempreferences:com.apple.Accessibility-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.universalaccess",
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                statusNote = "请在辅助功能 → 朗读与口述 → 系统声音中下载增强中文语音"
                return
            }
        }
        statusNote = "无法打开系统设置，请手动前往辅助功能下载增强语音"
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLogin = enabled
        do {
            if enabled {
                try FileManager.default.createDirectory(
                    at: launchAgentURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let plist = """
                <?xml version="1.0" encoding="UTF-8"?>
                <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                <plist version="1.0">
                <dict>
                    <key>Label</key>
                    <string>com.voice-agy.menubar</string>
                    <key>ProgramArguments</key>
                    <array>
                        <string>\(appExecutablePath)</string>
                    </array>
                    <key>RunAtLoad</key>
                    <true/>
                    <key>KeepAlive</key>
                    <false/>
                </dict>
                </plist>
                """
                try plist.write(to: launchAgentURL, atomically: true, encoding: .utf8)
                statusNote = "已开启开机自启"
            } else {
                if FileManager.default.fileExists(atPath: launchAgentURL.path) {
                    try FileManager.default.removeItem(at: launchAgentURL)
                }
                statusNote = "已关闭开机自启"
            }
        } catch {
            statusNote = "更新开机自启失败"
        }
    }

    func quitApp() {
        flushConfigSave()
        engine.stop()
        bannerManager.dismiss()
        audioMonitor.stop()
        ipcServer?.stop()
        NSApplication.shared.terminate(nil)
    }
}
