import AppKit
import Foundation
import SwiftUI
import VoiceAgyCore

@MainActor
final class AppStore: ObservableObject {
    @Published var config: VoiceConfig
    @Published var edgeVoices: [EdgeVoiceInfo]
    @Published var systemVoices: [SystemVoiceInfo]
    @Published var launchAtLogin: Bool
    @Published var isLoadingVoices: Bool = false
    @Published var statusNote: String = ""
    @Published var activeTab: PanelTab = .control
    @Published var voiceSearch: String = ""
    @Published var voiceFilter: VoiceFilter = .chinese

    let engine = SpeechEngine()
    private var ipcServer: IPCServer?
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
        self.edgeVoices = EdgeTTS.loadCachedVoices()
        self.systemVoices = SpeechEngine.availableSystemVoices()

        let home = FileManager.default.homeDirectoryForCurrentUser
        self.launchAgentURL = home.appendingPathComponent("Library/LaunchAgents/com.voice-agy.menubar.plist")
        self.appExecutablePath = Bundle.main.executablePath
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        self.launchAtLogin = FileManager.default.fileExists(atPath: launchAgentURL.path)

        startIPCServer()

        Task { [weak self] in
            await self?.refreshEdgeVoices(force: false)
        }
    }

    deinit {
        ipcServer?.stop()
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
            config = VoiceConfig.load()
            systemVoices = SpeechEngine.availableSystemVoices()
            return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "reloaded")

        case "speak":
            config = VoiceConfig.load()
            guard config.enabled else {
                return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "disabled")
            }
            guard let text = request.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return IPCResponse(ok: false, message: "文本为空")
            }
            engine.speak(text, config: config)
            return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "queued")

        case "stop":
            engine.stop()
            return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "stopped")

        case "pause":
            engine.togglePause()
            return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: engine.playbackState.rawValue)

        case "replay":
            config = VoiceConfig.load()
            engine.replay(index: 0, config: config)
            return IPCResponse(ok: true, state: engine.playbackState.rawValue, message: "replaying")

        default:
            return IPCResponse(ok: false, message: "未知命令: \(request.cmd)")
        }
    }

    func updateConfig(_ mutate: (inout VoiceConfig) -> Void) {
        mutate(&config)
        config.synthTimeout = VoiceConfig.clampTimeout(config.synthTimeout)
        saveConfig()
    }

    func saveConfig() {
        do {
            try config.save()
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
        engine.speak(sample, config: config)
        statusNote = config.engine == .edgeTTS ? "正在合成 Edge-TTS 试听..." : "正在播报系统语音试听..."
    }

    func replayHistory(index: Int = 0) {
        guard !engine.recentHistory.isEmpty || !engine.lastSpokenText.isEmpty else {
            statusNote = "暂无可重播的记录"
            return
        }
        engine.replay(index: index, config: config)
        statusNote = "正在重播上一条"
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
        systemVoices = SpeechEngine.availableSystemVoices()
        statusNote = "已扫描 \(systemVoices.count) 个系统语音"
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
        engine.stop()
        ipcServer?.stop()
        NSApplication.shared.terminate(nil)
    }
}
