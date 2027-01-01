import SwiftUI
import VoiceAgyCore

struct VoiceAgyMenuBarApp: App {
    @StateObject private var store = AppStore()

    var body: some Scene {
        MenuBarExtra {
            MenuBarPanelView(store: store)
        } label: {
            Image(systemName: menuBarIconName)
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarIconName: String {
        if !store.config.enabled {
            return "speaker.slash.fill"
        }
        switch store.engine.playbackState {
        case .synthesizing, .playing:
            return "waveform"
        case .paused:
            return "pause.circle.fill"
        case .idle:
            return "speaker.wave.2.fill"
        }
    }
}

struct MenuBarPanelView: View {
    @ObservedObject var store: AppStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerBar

            Picker("面板", selection: $store.activeTab) {
                ForEach(AppStore.PanelTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if store.activeTab == .control {
                ControlTabView(
                    store: store,
                    voiceSearch: $store.voiceSearch,
                    voiceFilter: $store.voiceFilter
                )
            } else {
                SettingsTabView(store: store)
            }

            if !store.statusNote.isEmpty {
                Text(store.statusNote)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else if !store.engine.lastError.isEmpty {
                Text("上次异常: \(store.engine.lastError)")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
        .padding(12)
        .frame(width: 320)
        .onAppear {
            store.config = VoiceConfig.load()
            store.systemVoices = SpeechEngine.availableSystemVoices()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 6) {
            Image(systemName: store.config.enabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                .foregroundStyle(store.config.enabled ? Color.accentColor : Color.secondary)

            Text("Voice AGY")
                .font(.headline)

            statusBadge

            if !store.engine.pendingQueue.isEmpty {
                Text("+\(store.engine.pendingQueue.count)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.16), in: Capsule())
                    .foregroundStyle(Color.accentColor)
                    .help("队列中还有 \(store.engine.pendingQueue.count) 条待播报")
            }

            Spacer()

            if !store.engine.pendingQueue.isEmpty {
                Button {
                    store.skipCurrent()
                } label: {
                    Image(systemName: "forward.end.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("跳过当前，播放下一条")
            }

            Button {
                store.engine.togglePause()
            } label: {
                Image(systemName: store.engine.playbackState == .paused ? "play.fill" : "pause.fill")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(store.engine.playbackState != .playing && store.engine.playbackState != .paused)
            .help(store.engine.playbackState == .paused ? "继续播报" : "暂停播报")

            Button {
                store.engine.stop()
                store.statusNote = "已停止播报"
            } label: {
                Image(systemName: "stop.fill")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(store.engine.playbackState == .idle)
            .help("停止当前播报")

            Toggle("", isOn: Binding(
                get: { store.config.enabled },
                set: { store.setEnabled($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
        }
    }

    private var statusBadge: some View {
        let state = store.engine.playbackState
        let text = store.config.enabled ? state.displayName : "已静音"
        let color: Color = {
            if !store.config.enabled { return .secondary }
            switch state {
            case .playing, .synthesizing: return .accentColor
            case .paused: return .orange
            case .idle: return .green
            }
        }()

        return Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }
}

private struct ControlTabView: View {
    @ObservedObject var store: AppStore
    @Binding var voiceSearch: String
    @Binding var voiceFilter: AppStore.VoiceFilter

    private let ratePresets: [(String, Double)] = [
        ("原速", 0),
        ("+15%", 15),
        ("+25%", 25),
        ("+35%", 35),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("语音引擎", selection: Binding(
                get: { store.config.engine },
                set: { engine in store.updateConfig { $0.engine = engine } }
            )) {
                ForEach(VoiceEngine.allCases, id: \.self) { engine in
                    Text(engine.displayName).tag(engine)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if store.config.engine == .customHTTP {
                httpTTSSection
            } else {
                voiceSection
            }

            prosodySection

            HStack(spacing: 8) {
                Button {
                    store.testPlayback()
                } label: {
                    Label("试听", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)

                if store.engine.recentHistory.count > 1 {
                    Menu {
                        ForEach(Array(store.engine.recentHistory.enumerated()), id: \.offset) { idx, item in
                            Button {
                                store.replayHistory(index: idx)
                            } label: {
                                Text(String(item.prefix(26)) + (item.count > 26 ? "…" : ""))
                            }
                        }
                    } label: {
                        Label("重播", systemImage: "arrow.counterclockwise")
                    } primaryAction: {
                        store.replayHistory(index: 0)
                    }
                    .controlSize(.regular)
                } else {
                    Button {
                        store.replayHistory(index: 0)
                    } label: {
                        Label("重播", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(store.engine.lastSpokenText.isEmpty)
                }
            }
        }
    }

    private var httpTTSSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                ForEach(OpenAICompatibleTTS.presets) { preset in
                    Button(preset.name) {
                        store.applyHTTPTTSPreset(preset)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .tint(store.config.httpTTSBaseURL == preset.baseURL ? .accentColor : .secondary)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 6) {
                TextField("服务地址 (/v1/audio/speech)", text: Binding(
                    get: { store.config.httpTTSBaseURL },
                    set: { val in store.updateConfig { $0.httpTTSBaseURL = val } }
                ))
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)

                HStack(spacing: 6) {
                    TextField("模型", text: Binding(
                        get: { store.config.httpTTSModel },
                        set: { val in store.updateConfig { $0.httpTTSModel = val } }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)

                    TextField("音色", text: Binding(
                        get: { store.config.httpTTSVoice },
                        set: { val in store.updateConfig { $0.httpTTSVoice = val } }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                }

                HStack(spacing: 6) {
                    Text("格式")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Picker("", selection: Binding(
                        get: { store.config.httpTTSFormat },
                        set: { val in store.updateConfig { $0.httpTTSFormat = val } }
                    )) {
                        ForEach(VoiceConfig.supportedHTTPTTSFormats, id: \.self) { fmt in
                            Text(fmt.uppercased()).tag(fmt)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 78)

                    Spacer()

                    Button {
                        Task { await store.testHTTPTTSConnection() }
                    } label: {
                        if store.isTestingHTTPTTS {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Label("测试连通", systemImage: "antenna.radiowaves.left.and.right")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(store.isTestingHTTPTTS)
                }

                HStack(spacing: 4) {
                    SecureField(
                        store.hasHTTPTTSAPIKey ? "已存 Keychain (输入覆盖)" : "API Key (本机留空)",
                        text: $store.httpTTSAPIKeyInput
                    )
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)

                    Button("保存") {
                        store.saveHTTPTTSAPIKey(store.httpTTSAPIKeyInput)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(store.httpTTSAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if store.hasHTTPTTSAPIKey {
                        Button("清除") {
                            store.clearHTTPTTSAPIKey()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .padding(8)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
            )
        }
    }

    private var voiceSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("搜索音色...", text: $voiceSearch)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)

                if store.config.engine == .edgeTTS {
                    Button {
                        Task { await store.refreshEdgeVoices(force: true) }
                    } label: {
                        if store.isLoadingVoices {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("刷新全量 Edge-TTS 音色")
                } else {
                    Button {
                        store.openSystemVoiceSettings()
                    } label: {
                        Image(systemName: "arrow.down.circle")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("前往系统设置下载免费增强中文语音")
                }
            }

            HStack(spacing: 4) {
                ForEach(AppStore.VoiceFilter.allCases, id: \.self) { filter in
                    if store.config.engine == .macOSSay && filter == .multilingual {
                        EmptyView()
                    } else {
                        Button(filter.rawValue) {
                            voiceFilter = filter
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .tint(voiceFilter == filter ? .accentColor : .secondary)
                    }
                }
                Spacer()
            }

            ScrollView {
                LazyVStack(spacing: 3) {
                    if store.config.engine == .edgeTTS {
                        edgeVoiceRows
                    } else {
                        systemVoiceRows
                    }
                }
                .padding(3)
            }
            .frame(height: 145)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
            )
        }
    }

    @ViewBuilder
    private var edgeVoiceRows: some View {
        let filtered = filteredEdgeVoices
        if filtered.isEmpty {
            Text("没有匹配的音色")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
        } else {
            ForEach(filtered) { voice in
                VoiceRowView(
                    title: voice.displayTitle,
                    subtitle: voice.displaySubtitle,
                    isSelected: store.config.voice == voice.shortName,
                    isFavorite: store.isFavorite(voice.shortName),
                    onSelect: { store.updateConfig { $0.voice = voice.shortName } },
                    onToggleFavorite: { store.toggleFavorite(voice.shortName) }
                )
            }
        }
    }

    @ViewBuilder
    private var systemVoiceRows: some View {
        let filtered = filteredSystemVoices
        if filtered.isEmpty {
            Text("没有匹配的系统语音")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
        } else {
            ForEach(filtered) { voice in
                VoiceRowView(
                    title: voice.name,
                    subtitle: voice.displaySubtitle,
                    isSelected: store.config.sayVoice == voice.identifier || store.config.sayVoice == voice.name,
                    isFavorite: store.isFavorite(voice.identifier),
                    onSelect: { store.updateConfig { $0.sayVoice = voice.identifier } },
                    onToggleFavorite: { store.toggleFavorite(voice.identifier) }
                )
            }
        }
    }

    private var filteredEdgeVoices: [EdgeVoiceInfo] {
        let query = voiceSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.edgeVoices.filter { voice in
            let matchesFilter: Bool = {
                switch voiceFilter {
                case .chinese: return voice.isChinese
                case .multilingual: return voice.isMultilingual
                case .english: return voice.isEnglish
                case .favorites: return store.isFavorite(voice.shortName)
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

    private var filteredSystemVoices: [SystemVoiceInfo] {
        let query = voiceSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.systemVoices.filter { voice in
            let matchesFilter: Bool = {
                switch voiceFilter {
                case .chinese: return voice.isChinese
                case .multilingual: return true
                case .english: return voice.isEnglish
                case .favorites: return store.isFavorite(voice.identifier)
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

    private var prosodySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("语速")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(store.config.rate)
                        .font(.caption.monospacedDigit())
                }
                Slider(
                    value: Binding(
                        get: { ProsodyParser.parsePercent(store.config.rate, fallback: 15) },
                        set: { val in store.updateConfig { $0.rate = ProsodyParser.formatPercent(val) } }
                    ),
                    in: -30...60,
                    step: 5
                )
                HStack(spacing: 4) {
                    ForEach(ratePresets, id: \.0) { label, pct in
                        let current = Int(ProsodyParser.parsePercent(store.config.rate, fallback: 15).rounded())
                        Button(label) {
                            store.updateConfig { $0.rate = ProsodyParser.formatPercent(pct) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .tint(current == Int(pct) ? .accentColor : .secondary)
                    }
                }
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("音量")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(store.config.volume)
                            .font(.caption2.monospacedDigit())
                    }
                    Slider(
                        value: Binding(
                            get: { ProsodyParser.parsePercent(store.config.volume, fallback: 0) },
                            set: { val in store.updateConfig { $0.volume = ProsodyParser.formatPercent(val) } }
                        ),
                        in: -50...50,
                        step: 5
                    )
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("音调")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(store.config.pitch)
                            .font(.caption2.monospacedDigit())
                    }
                    Slider(
                        value: Binding(
                            get: { ProsodyParser.parseHz(store.config.pitch, fallback: 0) },
                            set: { val in store.updateConfig { $0.pitch = ProsodyParser.formatHz(val) } }
                        ),
                        in: -20...20,
                        step: 2
                    )
                }
            }
        }
    }
}

private struct VoiceRowView: View {
    let title: String
    let subtitle: String
    let isSelected: Bool
    let isFavorite: Bool
    let onSelect: () -> Void
    let onToggleFavorite: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onSelect) {
                HStack(spacing: 6) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.caption)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.5))

                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.caption.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onToggleFavorite) {
                Image(systemName: isFavorite ? "star.fill" : "star")
                    .font(.caption2)
                    .foregroundStyle(isFavorite ? .yellow : .secondary.opacity(0.5))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            isSelected ? Color.accentColor.opacity(0.12) : Color.clear,
            in: RoundedRectangle(cornerRadius: 5)
        )
    }
}

private struct SettingsTabView: View {
    @ObservedObject var store: AppStore

    private let maxCharOptions: [(String, Int)] = [
        ("150", 150),
        ("300", 300),
        ("600", 600),
        ("不限", 0),
    ]

    private let timeoutOptions: [(String, Double)] = [
        ("3s", 3.0),
        ("6s", 6.0),
        ("10s", 10.0),
    ]

    private let bannerDurationOptions: [(String, Double)] = [
        ("4s", 4.0),
        ("6s", 6.0),
        ("10s", 10.0),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                // 播报内容
                VStack(alignment: .leading, spacing: 6) {
                    Text("播报内容")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    Picker("模式", selection: Binding(
                        get: { store.config.speechMode },
                        set: { mode in store.updateConfig { $0.speechMode = mode } }
                    )) {
                        ForEach(SpeechMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    Toggle("优先朗读 <spoken> 标签", isOn: Binding(
                        get: { store.config.preferSpokenTag },
                        set: { val in store.updateConfig { $0.preferSpokenTag = val } }
                    ))
                    .font(.caption)

                    if store.config.speechMode == .aiSummary {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Apple 端侧模型: \(SpeechSummarizer.appleFMAvailabilityDescription())")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)

                            HStack {
                                Text("摘要来源")
                                    .font(.caption)
                                Spacer()
                                Picker("", selection: Binding(
                                    get: { store.config.summaryProvider },
                                    set: { val in store.updateConfig { $0.summaryProvider = val } }
                                )) {
                                    ForEach(SummaryProvider.allCases, id: \.self) { provider in
                                        Text(provider.displayName).tag(provider)
                                    }
                                }
                                .pickerStyle(.menu)
                                .labelsHidden()
                                .controlSize(.small)
                                .frame(width: 112)
                            }

                            if store.config.summaryProvider == .auto || store.config.summaryProvider == .openaiCompat {
                                TextField("兼容 LLM 地址 (如 http://127.0.0.1:11434)", text: Binding(
                                    get: { store.config.summaryBaseURL },
                                    set: { val in store.updateConfig { $0.summaryBaseURL = val } }
                                ))
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)

                                TextField("模型名称 (如 qwen3:1.7b)", text: Binding(
                                    get: { store.config.summaryModel },
                                    set: { val in store.updateConfig { $0.summaryModel = val } }
                                ))
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)

                                HStack(spacing: 4) {
                                    SecureField(
                                        store.hasSummaryAPIKey ? "已存 Keychain (输入覆盖)" : "API Key (本机留空)",
                                        text: $store.summaryAPIKeyInput
                                    )
                                    .textFieldStyle(.roundedBorder)
                                    .controlSize(.small)

                                    Button("保存") {
                                        store.saveSummaryAPIKey(store.summaryAPIKeyInput)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(store.summaryAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                                    if store.hasSummaryAPIKey {
                                        Button("清除") {
                                            store.clearSummaryAPIKey()
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                }
                            }
                        }
                        .padding(8)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.secondary.opacity(0.18), lineWidth: 1)
                        )
                    }

                    if store.config.speechMode != .full {
                        HStack {
                            Text("最大字数")
                                .font(.caption)
                            Spacer()
                            Picker("", selection: Binding(
                                get: { store.config.maxChars },
                                set: { count in store.updateConfig { $0.maxChars = count } }
                            )) {
                                ForEach(maxCharOptions, id: \.1) { title, count in
                                    Text(title).tag(count)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 195)
                        }
                    }

                    Toggle("跳过纯代码 / 表格回复", isOn: Binding(
                        get: { store.config.skipCodeOnly },
                        set: { val in store.updateConfig { $0.skipCodeOnly = val } }
                    ))
                    .font(.caption)

                    Toggle("截断时附带提示语", isOn: Binding(
                        get: { !store.config.truncationSuffix.isEmpty },
                        set: { enabled in
                            store.updateConfig {
                                $0.truncationSuffix = enabled ? VoiceConfig.defaultTruncationSuffix : ""
                            }
                        }
                    ))
                    .font(.caption)

                    if !store.config.truncationSuffix.isEmpty {
                        TextField("截断提示语", text: Binding(
                            get: { store.config.truncationSuffix },
                            set: { val in store.updateConfig { $0.truncationSuffix = val } }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    }
                }

                Divider()

                // 事件触发
                VStack(alignment: .leading, spacing: 5) {
                    Text("事件触发")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    Toggle("回复完成播报", isOn: Binding(
                        get: { store.config.notifyOnReply },
                        set: { val in store.updateConfig { $0.notifyOnReply = val } }
                    ))
                    .font(.caption)

                    Toggle("AI 提问确认提醒", isOn: Binding(
                        get: { store.config.notifyOnQuestion },
                        set: { val in store.updateConfig { $0.notifyOnQuestion = val } }
                    ))
                    .font(.caption)

                    Toggle("任务报错 / 达上限提醒", isOn: Binding(
                        get: { store.config.notifyOnError },
                        set: { val in store.updateConfig { $0.notifyOnError = val } }
                    ))
                    .font(.caption)

                    Toggle("新消息自动打断播报", isOn: Binding(
                        get: { store.config.interruptOnNewTurn },
                        set: { val in store.updateConfig { $0.interruptOnNewTurn = val } }
                    ))
                    .font(.caption)
                }

                Divider()

                // 防打扰与播报队列
                VStack(alignment: .leading, spacing: 6) {
                    Text("防打扰与播报队列")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    HStack {
                        Text("并发策略")
                            .font(.caption)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { store.config.queueBehavior },
                            set: { val in store.updateConfig { $0.queueBehavior = val } }
                        )) {
                            ForEach(QueueBehavior.allCases, id: \.self) { behavior in
                                Text(behavior.displayName).tag(behavior)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 155)
                    }

                    Toggle("多项目切换播报来源名", isOn: Binding(
                        get: { store.config.announceSourcePrefix },
                        set: { val in store.updateConfig { $0.announceSourcePrefix = val } }
                    ))
                    .font(.caption)

                    Toggle("开会 / 麦克风占用时静音转横幅", isOn: Binding(
                        get: { store.config.muteDuringMeeting },
                        set: { val in store.updateConfig { $0.muteDuringMeeting = val } }
                    ))
                    .font(.caption)

                    Toggle("仅连接耳机时播报", isOn: Binding(
                        get: { store.config.headphonesOnly },
                        set: { val in store.updateConfig { $0.headphonesOnly = val } }
                    ))
                    .font(.caption)

                    HStack {
                        Text("Antigravity 在前台")
                            .font(.caption)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { store.config.foregroundPolicy },
                            set: { val in store.updateConfig { $0.foregroundPolicy = val } }
                        )) {
                            ForEach(ForegroundPolicy.allCases, id: \.self) { policy in
                                Text(policy.displayName).tag(policy)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 112)
                    }
                }

                Divider()

                // 桌面视觉横幅
                VStack(alignment: .leading, spacing: 6) {
                    Text("桌面视觉横幅")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    Toggle("启用桌面视觉横幅", isOn: Binding(
                        get: { store.config.bannerEnabled },
                        set: { val in store.updateConfig { $0.bannerEnabled = val } }
                    ))
                    .font(.caption)

                    if store.config.bannerEnabled {
                        HStack {
                            Text("位置")
                                .font(.caption)
                            Spacer()
                            Picker("", selection: Binding(
                                get: { store.config.bannerPosition },
                                set: { val in store.updateConfig { $0.bannerPosition = val } }
                            )) {
                                ForEach(BannerPosition.allCases, id: \.self) { pos in
                                    Text(pos.displayName).tag(pos)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 155)
                        }

                        HStack {
                            Text("停留")
                                .font(.caption)
                            Spacer()
                            Picker("", selection: Binding(
                                get: { nearestBannerDuration(store.config.bannerDuration) },
                                set: { val in store.updateConfig { $0.bannerDuration = val } }
                            )) {
                                ForEach(bannerDurationOptions, id: \.1) { title, sec in
                                    Text(title).tag(sec)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 135)
                        }

                        Button {
                            store.previewBanner()
                        } label: {
                            Label("预览横幅", systemImage: "macwindow.badge.plus")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                Divider()

                // 网络与容错
                VStack(alignment: .leading, spacing: 6) {
                    Text("网络与容错")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    HStack {
                        Text("代理策略")
                            .font(.caption)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { store.config.proxyMode },
                            set: { val in store.updateConfig { $0.proxyMode = val } }
                        )) {
                            ForEach(ProxyMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 155)
                    }

                    HStack {
                        Text("合成超时")
                            .font(.caption)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { nearestTimeout(store.config.synthTimeout) },
                            set: { val in store.updateConfig { $0.synthTimeout = val } }
                        )) {
                            ForEach(timeoutOptions, id: \.1) { title, sec in
                                Text(title).tag(sec)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 135)
                    }

                    Toggle("超时或断网自动降级 macOS 语音", isOn: Binding(
                        get: { store.config.fallbackToSay },
                        set: { val in store.updateConfig { $0.fallbackToSay = val } }
                    ))
                    .font(.caption)
                }

                Divider()

                // 系统与诊断
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("音色库: Edge \(store.edgeVoices.count) · 系统 \(store.systemVoices.count)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("刷新系统音色") {
                            store.refreshSystemVoices()
                        }
                        .buttonStyle(.link)
                        .font(.caption2)
                    }

                    HStack {
                        Toggle("开机自启", isOn: Binding(
                            get: { store.launchAtLogin },
                            set: { store.setLaunchAtLogin($0) }
                        ))
                        .toggleStyle(.checkbox)
                        .font(.caption)

                        Spacer()

                        Button("退出图标") {
                            store.quitApp()
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.trailing, 4)
        }
        .frame(maxHeight: 330)
    }

    private func nearestTimeout(_ value: Double) -> Double {
        timeoutOptions.map(\.1).min(by: { abs($0 - value) < abs($1 - value) }) ?? 6.0
    }

    private func nearestBannerDuration(_ value: Double) -> Double {
        bannerDurationOptions.map(\.1).min(by: { abs($0 - value) < abs($1 - value) }) ?? 6.0
    }
}
