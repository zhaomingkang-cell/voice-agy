# AGENTS.md

## 项目概述

`voice-agy` 是面向 Antigravity 的**纯原生 Swift 单体轻应用**（零第三方依赖），同时提供常驻 macOS 菜单栏控制中心、本地 Unix Socket 守护服务、无头 CLI 与毫秒级生命周期 Hook：
- **生命周期 Hook**：通过 `~/.gemini/config/hooks.json` 调用 `voice-agy hook`：
  - `Stop`：`NO_TOOL_CALL` 正常回复结束时尾部倒序读取 `transcript.jsonl` 并异步播报；`ERROR` / 达上限时简短语音提醒。
  - `PreToolUse`（`matcher: "ask_question"`）：AI 提问等待用户确认时语音提醒。
  - `PreInvocation`：仅当 `invocationNum == 0`（用户开启新回合）时立刻打断未播完语音，避免工具调用期间频繁触发。
- **三引擎体系**：
  - **Edge-TTS**：原生 `URLSessionWebSocketTask` 流式合成 + v2 `Sec-MS-GEC` DRM + 短首句并发预取 + 缓存全量音色，支持短超时直连回退与自动降级。
  - **macOS 原生**：`AVSpeechSynthesizer` 离线零延迟，动态扫描标准/增强/高阶系统语音，支持一键跳转系统设置下载免费增强中文语音。
  - **HTTP TTS**：纯 `URLSession` 对接 OpenAI 兼容 `/v1/audio/speech`，本机地址强制直连绕过代理，内置 `mlx-audio` / `kokoro-fastapi` / `OpenAI TTS` 预设与连通测试，可选 API Key 存 Keychain。
- **智能摘要、防打扰与视觉横幅**：支持 `<spoken>` 标签 → Apple `FoundationModels` / 兼容本地 LLM → 结论优先启发式三级摘要；基于 `CoreAudio` + `AppKit` 实现会议占麦静音、仅耳机、前台策略与多任务顺序排队，并通过非抢焦点 `NSPanel` 展示桌面视觉横幅。
- **双入口架构**：
  - `dist/VoiceAgy.app/Contents/MacOS/VoiceAgy` 无参数启动即常驻菜单栏（`LSUIElement = true`），保留带参 CLI 兼容；
  - `dist/VoiceAgy.app/Contents/MacOS/voice-agy-cli`（`~/.local/bin/voice-agy` 软链）仅依赖 `VoiceAgyHookCore`（零 AppKit/SwiftUI/AVFoundation/CoreAudio），专用于毫秒级 Hook 与高频 CLI，需音频/Keychain 的慢命令透明 `execv` 回主程序。

## 目录结构

```text
Package.swift
README.md
docs/
  GUIDE.md                 # 小白使用说明与高频场景配置
Sources/
  VoiceAgyHookCore/        # 零 UI/音频依赖热路径核心（仅 Foundation + Darwin）
    Config.swift           # VoiceConfig 持久化、stat 变更签名与路径解析
    Cleaner.swift          # 单趟 UTF-8 状态机清洗、4 种模式、<spoken> 提取与流式分段
    Transcript.swift       # 64KB pread 倒序字节扫描 + memmem 预筛与 truncated_fields 回退
    HookHandler.swift      # Stop / PreToolUse / PreInvocation 分发（含 Edge 预热）
    IPC.swift              # 非阻塞 kqueue Unix Domain Socket 服务与 poll 客户端
  VoiceAgyCore/            # 音频、网络与系统集成层（@_exported import VoiceAgyHookCore）
    Exports.swift
    EdgeDRM.swift          # Edge-TTS v2 Sec-MS-GEC、POSIX gmtime_r 与零分配 Hex
    EdgeTTS.swift          # 预热 WS 连接池、Happy Eyeballs 竞速、流式帧切片与音色缓存
    OpenAICompatibleTTS.swift # Keep-Alive /v1/audio/speech 流式客户端、预设与连通测试
    StreamingAudioPlayer.swift # AudioFileStream + AudioQueue 实时流式播放器（缓冲池复用）
    SpeechSummarizer.swift # 清洗优先 + SSE 流式三级口语摘要（含流式 <think> 过滤）
    AudioEnvironment.swift # 事件驱动 CoreAudio/NSWorkspace 监控与防打扰策略
    KeychainStore.swift    # macOS Keychain API Key 存取封装
    SpeechEngine.swift     # 统一流式播报、无缝多段续播、多任务队列与暂停/跳过/重播
  VoiceAgyCLI/
    main.swift             # 轻量无头 CLI / Hook 入口（kqueue EVFILT_PROC 等待退出）
  VoiceAgyApp/
    main.swift             # 菜单栏 App 与兼容 CLI 分发
    CLI.swift              # 完整命令行实现
    AppStore.swift         # 状态管理、IPC 服务端、防抖落盘与异步系统音色扫描
    BannerManager.swift    # 非抢焦点 NSPanel 悬浮横幅（单次截止睡眠无轮询）
    BannerView.swift       # SwiftUI 磨砂玻璃桌面视觉横幅卡片
    MenuBarView.swift      # 320pt 紧凑双标签菜单栏弹窗（隔离播放态重绘）
  VoiceAgyBench/
    main.swift             # Release 性能微基准与实时 Edge-TTS TTFA 探测
Tests/
  VoiceAgyCoreTests/
    VoiceAgyCoreTests.swift
scripts/
  build_app.sh             # release 打包 VoiceAgy + voice-agy-cli、签名并软链 ~/.local/bin/voice-agy
```

## 常用开发与验证命令

- **运行单元测试**：`swift test`
- **构建发布版 App 并安装 CLI 软链**：`./scripts/build_app.sh`
- **重启菜单栏图标**：`voice-agy bar stop && voice-agy bar`
- **常用诊断 / 预览**：`voice-agy status` / `voice-agy banner test` / `voice-agy summary status` / `voice-agy http-tts status`

## 修改约定

- **Hook 绝不阻塞**：`voice-agy hook` 必须毫秒级向 stdout 输出 `{}\n` 并以 `0` 退出；绝不在 Hook 进程内执行 LLM 摘要或初始化 AppKit，IPC 超时（250–350ms）时退回后台子进程播报，异常写入 `~/.config/voice-agy/last_error.log`。
- **配置向后兼容**：`~/.config/voice-agy/state.json` 增删字段时必须保留默认值，兼容旧版 snake_case 键名；API Key 仅存 macOS Keychain，禁止明文落盘 `state.json`。
- **零外部依赖与隐私安全**：仅使用 macOS 系统框架，不引入第三方包；提交前确保仓库内无真实用户名、私人路径、邮箱或密钥。
