# AGENTS.md

## 项目概述

`voice-agy` 是面向 Antigravity 的**纯原生 Swift 单体轻应用**（零第三方依赖），同时提供常驻 macOS 菜单栏控制中心、本地 Unix Socket 守护服务、无头 CLI 与毫秒级生命周期 Hook：
- **生命周期 Hook**：通过 `~/.gemini/config/hooks.json` 调用 `voice-agy hook`：
  - `Stop`：`NO_TOOL_CALL` 正常回复结束时尾部倒序读取 `transcript.jsonl` 并异步播报；`ERROR` / 达上限时简短语音提醒。
  - `PreToolUse`（`matcher: "ask_question"`）：AI 提问等待用户确认时语音提醒。
  - `PreInvocation`：仅当 `invocationNum == 0`（用户开启新回合）时立刻打断未播完语音，避免工具调用期间频繁触发。
- **双免费引擎**：
  - **Edge-TTS**（原生 `URLSessionWebSocketTask` 流式合成 + v2 `Sec-MS-GEC` DRM + 短首句优先分块并发预取 + `AVAudioPlayer` 内存播放，动态拉取缓存全量音色，支持短超时直连回退与自动降级）。
  - **macOS 原生**（`AVSpeechSynthesizer` 离线零延迟，动态扫描标准/增强/高阶系统语音，支持一键跳转系统设置下载免费增强中文语音）。
- **单二进制入口**：`dist/VoiceAgy.app/Contents/MacOS/VoiceAgy` 无参数启动即常驻菜单栏（`LSUIElement = true`）；带子命令（`hook` / `on` / `off` / `stop` / `pause` / `replay` / `status` / `voices` 等）则走无头 CLI，完全不初始化 AppKit。

## 目录结构

```text
Package.swift
Sources/
  VoiceAgyCore/
    Config.swift        # VoiceConfig 持久化 (~/.config/voice-agy/state.json) 与路径解析
    Cleaner.swift       # 口语化 Markdown 清洗、3 种播报模式与短首句分块
    Transcript.swift    # transcript.jsonl 尾部倒序读取与 truncated_fields 回退
    EdgeDRM.swift       # Edge-TTS v2 Sec-MS-GEC (CS64 + SHA-256) 与时钟校准
    EdgeTTS.swift       # 原生 WebSocket 流式合成、全量音色拉取缓存与超时控制
    SpeechEngine.swift  # AVAudioPlayer / AVSpeechSynthesizer 统一播报与暂停/重播
    HookHandler.swift   # Stop / PreToolUse / PreInvocation 纯函数分发
    IPC.swift           # POSIX Unix Domain Socket (~/.config/voice-agy/daemon.sock)
  VoiceAgyApp/
    main.swift          # 统一分发无头 CLI / Hook 与菜单栏 App
    CLI.swift           # voice-agy 命令行接口
    AppStore.swift      # 状态管理、IPC 服务端与开机自启
    MenuBarView.swift   # 320pt 紧凑双标签菜单栏弹窗（控制 / 设置）
Tests/
  VoiceAgyCoreTests/
    VoiceAgyCoreTests.swift
scripts/
  build_app.sh          # swift build -c release 打包 dist/VoiceAgy.app 并软链 ~/.local/bin/voice-agy
```

## 常用开发与验证命令

- **运行单元测试**：`swift test`
- **构建发布版 App 并安装 CLI 软链**：`./scripts/build_app.sh`
- **重启菜单栏图标**：`voice-agy bar stop && voice-agy bar`
- **查看状态 / 刷新音色 / 试听**：`voice-agy status` / `voice-agy voices --refresh` / `voice-agy test "测试语音"`

## 修改约定

- **Hook 绝不阻塞**：`voice-agy hook` 必须毫秒级向 stdout 输出 `{}\n` 并以 `0` 退出；IPC 超时（250–350ms）时直接退回后台子进程播报，异常写入 `~/.config/voice-agy/last_error.log`。
- **配置向后兼容**：`~/.config/voice-agy/state.json` 增删字段时必须保留默认值，兼容旧版 snake_case 键名。
- **零外部依赖与隐私安全**：仅使用 macOS 系统框架，不引入第三方包；提交前确保仓库内无真实用户名、私人路径、邮箱或密钥。
