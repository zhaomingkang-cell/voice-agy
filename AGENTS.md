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
- **单二进制入口**：`dist/VoiceAgy.app/Contents/MacOS/VoiceAgy` 无参数启动即常驻菜单栏（`LSUIElement = true`）；带子命令（`hook` / `on` / `off` / `stop` / `skip` / `pause` / `replay` / `status` / `summary` / `http-tts` / `banner` / `dnd` 等）则走无头 CLI，完全不初始化 AppKit。

## 目录结构

```text
Package.swift
README.md
docs/
  GUIDE.md                 # 小白使用说明与高频场景配置
Sources/
  VoiceAgyCore/
    Config.swift           # VoiceConfig 持久化 (~/.config/voice-agy/state.json) 与路径解析
    Cleaner.swift          # 口语化 Markdown 清洗、4 种播报模式、<spoken> 提取与短首句分块
    Transcript.swift       # transcript.jsonl 尾部倒序读取与 truncated_fields 回退
    EdgeDRM.swift          # Edge-TTS v2 Sec-MS-GEC (CS64 + SHA-256) 与时钟校准
    EdgeTTS.swift          # 原生 WebSocket 流式合成、全量音色拉取缓存与超时控制
    OpenAICompatibleTTS.swift # OpenAI /v1/audio/speech 兼容客户端、预设与连通测试
    SpeechSummarizer.swift # 三级异步口语摘要（<spoken> / Apple FM / 兼容 LLM / 启发式）
    AudioEnvironment.swift # CoreAudio 耳机/占麦探测、前台应用检测与防打扰策略
    KeychainStore.swift    # macOS Keychain API Key 存取封装
    SpeechEngine.swift     # 三引擎统一播报、多任务顺序排队与暂停/跳过/重播
    HookHandler.swift      # Stop / PreToolUse / PreInvocation 纯函数分发与来源提取
    IPC.swift              # POSIX Unix Domain Socket (~/.config/voice-agy/daemon.sock)
  VoiceAgyApp/
    main.swift             # 统一分发无头 CLI / Hook 与菜单栏 App
    CLI.swift              # voice-agy 命令行接口
    AppStore.swift         # 状态管理、IPC 服务端、防打扰分流与开机自启
    BannerManager.swift    # 非抢焦点 NSPanel 悬浮横幅生命周期与自动消失
    BannerView.swift       # SwiftUI 磨砂玻璃桌面视觉横幅卡片
    MenuBarView.swift      # 320pt 紧凑双标签菜单栏弹窗（控制 / 设置）
Tests/
  VoiceAgyCoreTests/
    VoiceAgyCoreTests.swift
scripts/
  build_app.sh             # release 打包 dist/VoiceAgy.app、Ad-hoc 签名并软链 ~/.local/bin/voice-agy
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
