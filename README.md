# voice-agy

面向 **Antigravity** 的纯原生 Swift 轻量自动语音播报与菜单栏控制中心（零第三方依赖，无需 Python / `uv` 环境）。

## 核心特性

- **极速跟手**：单个原生 Swift 二进制同时充当菜单栏常驻服务、Unix Socket 守护进程、CLI 与 Hook 入口；Hook 毫秒级返回，音频采用**短首句优先分块并发预取 + 内存播放**。
- **纯免费双引擎**：
  - **Edge-TTS**：原生 WebSocket 流式合成，动态拉取并缓存微软全量音色（支持中文 / 多语言 / 英文筛选、搜索与收藏），内置短超时直连回退与自动降级。
  - **macOS 原生**：离线零延迟 `AVSpeechSynthesizer`，自动识别系统增强 / 高阶语音，并支持一键打开系统设置下载苹果免费增强中文语音。
- **口语化播报策略**：自动过滤代码块、表格、URL 与路径，支持 **精简要点 / 首段结论 / 全文朗读** 三种模式，以及跳过纯代码回复与自定义截断提示语。
- **全生命周期智能提醒**：
  - `Stop`：正常回复完成自动播报；报错或达到上限时简短提醒。
  - `PreToolUse`（`ask_question`）：AI 发起提问等你确认时语音提醒。
  - `PreInvocation`：仅在 `invocationNum == 0`（新回合开始）时立刻打断未播完语音。
- **双标签极简控制中心（320px）**：「控制」页切换引擎、音色与语速/音量/音调，支持暂停/继续/停止/重播最近记录；「设置」页管理播报模式、事件开关、代理策略、超时降级与开机自启。

## 构建与安装

要求：macOS 14+，Xcode Command Line Tools（Swift 5.10+）。

```bash
./scripts/build_app.sh
voice-agy bar
```

构建脚本会编译发布版 `dist/VoiceAgy.app` 并在 `~/.local/bin/voice-agy` 创建符号链接。

## Antigravity Hook 配置

在 `~/.gemini/config/hooks.json` 中添加（将路径替换为你实际的 `voice-agy` 路径）：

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
voice-agy status                 # 查看守护服务与当前配置
voice-agy on | off               # 开启 / 关闭自动播报
voice-agy stop | pause | replay  # 停止 / 暂停继续 / 重播上一条
voice-agy engine edge-tts        # 切换引擎 (edge-tts | macos-say)
voice-agy voice zh-CN-XiaoxiaoNeural
voice-agy rate +20%              # 语速 (-30% ~ +60%)
voice-agy volume +0%             # 音量
voice-agy pitch +0Hz             # 音调
voice-agy mode summary           # 播报模式 (summary | lead | full)
voice-agy max-chars 300          # 最大播报字数 (0 表示不限)
voice-agy voices --refresh       # 刷新并查看全量 Edge-TTS 音色
voice-agy test "你好，测试语音"   # 立即试听
voice-agy bar [start|stop]       # 启动 / 关闭菜单栏图标
```

## 开发与测试

```bash
swift test
```

## 许可

本项目仅供本地个人使用与学习参考，请遵守对应 TTS 服务的条款。
