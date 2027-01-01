# voice-agy

面向 **Antigravity** 的纯原生 Swift 轻量自动语音播报与菜单栏控制中心（零第三方依赖，无需 Python / `uv` 环境）。

> 第一次使用？直接看 **[小白使用说明](docs/GUIDE.md)**，2 分钟就能上手全部功能与高频防社死配置。

## 核心特性

- **极速跟手**：单个原生 Swift 二进制同时充当菜单栏常驻服务、Unix Socket 守护进程、CLI 与 Hook 入口；Hook 毫秒级返回，音频采用**短首句优先分块并发预取 + 内存播放**。
- **三引擎免费 / 本地语音**：
  - **Edge-TTS**：原生 WebSocket 流式合成，动态拉取并缓存微软全量音色（中文 / 多语言 / 英文筛选、搜索与收藏），内置短超时直连回退与自动降级。
  - **macOS 原生**：离线零延迟 `AVSpeechSynthesizer`，自动识别系统增强 / 高阶语音，支持一键前往系统设置下载免费增强中文语音。
  - **HTTP TTS（OpenAI 兼容）**：纯 `URLSession` 对接 `/v1/audio/speech` 协议，内置 `mlx-audio`、`kokoro-fastapi`、`OpenAI TTS` 一键预设与连通性测试；本机地址（`127.0.0.1` / `localhost` / `.local`）强制直连绕过系统代理，可选 API Key 安全存入 macOS Keychain。
- **口语化播报与三级智能摘要**：自动过滤代码块、表格、URL 与路径，支持 **AI摘要 / 精简 / 首段 / 全文** 四种模式：
  1. 优先提取显式 `<spoken>...</spoken>` 标签（自动忽略代码块内示例）；
  2. 支持 Apple `FoundationModels`（设备可用时）或任意 OpenAI 兼容 `/v1/chat/completions` 接口（自动剥离 `<think>...</think>`，本机直连，API Key 存 Keychain）；
  3. 不可用或超时自动降级至**结论优先启发式摘要**，避免机械截断背景铺垫。
- **场景智能防打扰与多任务队列**：
  - **会议 / 麦克风占用静音**：通过 CoreAudio 检测输入声道活跃状态（不申请麦克风权限），开会/通话时自动静音并转弹视觉横幅。
  - **仅耳机播报 & 前台窗口策略**：可设置仅连接耳机时出声，或当 Antigravity 在前台时「仅弹横幅 / 静默跳过」。
  - **顺序排队与来源前缀**：多任务并发完成时默认按顺序排队（上限 6 条、自动去重、支持一键跳过），切换来源项目时自动播报项目名前缀。
- **非抢焦点桌面视觉横幅**：基于 `NSPanel`（`.nonactivatingPanel` + `.floating` + 全空间可见）与 SwiftUI 磨砂玻璃卡片，支持右上角 / 顶部居中、鼠标悬停暂停倒计时、以及「暂停/继续」「停止」「下一条」「重播」「前往 Antigravity」快捷操作。
- **全生命周期智能提醒**：
  - `Stop`：正常回复完成自动播报；报错或达到上限时简短提醒。
  - `PreToolUse`（`ask_question`）：AI 发起提问等你确认时语音提醒。
  - `PreInvocation`：仅在 `invocationNum == 0`（新回合开始）时立刻打断未播完语音。
- **双标签极简控制中心（320px）**：「控制」页切换三引擎、音色 / HTTP 预设与语速/音量/音调，支持暂停/继续/跳过/停止/重播；「设置」页管理播报模式、AI 摘要后端、防打扰与队列、桌面横幅、事件开关、代理策略、超时降级与开机自启。

## 构建与安装

要求：macOS 14+，Xcode Command Line Tools（Swift 5.10+）。

```bash
./scripts/build_app.sh
voice-agy bar
```

构建脚本会编译发布版 `dist/VoiceAgy.app`、自动完成本地 Ad-hoc 签名，并在 `~/.local/bin/voice-agy` 创建符号链接。

## Antigravity Hook 配置

在 `~/.gemini/config/hooks.json` 中添加（确保 `~/.local/bin` 在 `PATH` 中，或替换为实际路径）：

```json
{
  "voice-agy-tts": {
    "enabled": true,
    "Stop": [
      {
        "type": "command",
        "command": "~/.local/bin/voice-agy hook",
        "timeout": 5
      }
    ],
    "PreInvocation": [
      {
        "type": "command",
        "command": "~/.local/bin/voice-agy hook",
        "timeout": 3
      }
    ],
    "PreToolUse": [
      {
        "matcher": "ask_question",
        "hooks": [
          {
            "type": "command",
            "command": "~/.local/bin/voice-agy hook",
            "timeout": 3
          }
        ]
      }
    ]
  }
}
```

## 常用 CLI 命令

```bash
voice-agy status                                        # 查看守护服务与当前全部配置
voice-agy on | off                                      # 开启 / 关闭自动播报
voice-agy stop | skip | pause | replay                  # 停止 / 跳过下一条 / 暂停继续 / 重播上一条
voice-agy engine <edge-tts|macos-say|custom-http>       # 切换语音引擎
voice-agy voice <id>                                    # 切换当前引擎音色
voice-agy rate +20%                                     # 语速 (-30% ~ +60%)
voice-agy volume +0%                                    # 音量
voice-agy pitch +0Hz                                    # 音调
voice-agy mode <ai-summary|summary|lead|full>           # 播报模式
voice-agy max-chars 300                                 # 最大播报字数 (0 表示不限)
voice-agy queue <queue|interrupt>                       # 并发策略（顺序排队 / 立即打断）
voice-agy banner <on|off|test|top-right|top-center|dismiss>
voice-agy dnd meeting <on|off>                          # 开会 / 麦克风占用静音
voice-agy dnd headphones <on|off>                       # 仅连接耳机时播报
voice-agy dnd foreground <always-speak|banner-only|silent>
voice-agy summary <status|provider|spoken-tag|llm>      # AI 摘要配置与 Apple 端侧状态
voice-agy http-tts <status|set|test>                    # OpenAI 兼容 HTTP TTS 配置与连通测试
voice-agy voices --refresh                              # 刷新并查看全量 Edge-TTS 音色
voice-agy test [--blocking] [--respect-dnd] [--source 名] "你好"
voice-agy bar [start|stop]                              # 启动 / 关闭菜单栏图标
```

## 开发与测试

```bash
swift test
```

## 许可

本项目仅供本地个人使用与学习参考，请遵守对应 TTS 服务的条款。
