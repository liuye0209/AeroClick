[English](README.md) | 简体中文

# AeroClick

> **状态：实验性原型（Experimental Prototype）— 已暂停单人维护 / 诚邀社区协助重构**
>
> AeroClick 是一个基于原生 Swift 6 开发的 macOS 语音触发桌面自动化实验原型。目前作者已停止单人修补式迭代——遗留的并非局部 Bug，而是需要重构的底层架构瓶颈。现完整公开源码，欢迎感兴趣的开发者查阅、提 Issue、提交 PR，或直接 Fork 重构。

## 项目定位

AeroClick 探索的是「只干活、不说话」的 macOS 语音直控交互：无 TTS 语音播报、无对话聊天框、不内置常驻重型本地大模型，仅通过麦克风按需录音、轻量级界面感知（Accessibility 树 + Apple Vision 本地 OCR 融合为 Set-of-Mark 元素表）、纯 JSON 动作规划，在安全护栏约束下直接执行桌面操作。

本项目**不是**开箱即用的成品助手，现阶段**不适合**作为日常生产工具。

## 项目现状与已实现模块

以下清单均对应当前仓库 `Sources/AeroClick` 与 `Tests/AeroClickTests` 中的真实代码实现：

| 分层 | 已实现模块 | 说明 |
| --- | --- | --- |
| **应用与触发层** | `AeroClickApp`、`RightOptionTrigger`、`MenuBarController`、`PermissionManager`（`PermissionGate`）、`URLRouter`、`ControlPanelWindowController`、`DiagnosticsService` | 菜单栏常驻应用（`LSUIElement`），基于 `CGEventTap` 的右 Option 监听（支持点按 / 按住说话、最长按住上限与去抖），串行 TCC 权限引导，`aeroclick://panel` 与 `aeroclick://diag/*` 诊断路由，脱敏诊断报告导出。 |
| **语音与 VAD 层** | `AudioRecorder`、`SilenceEndpointDetector`、`STTProvider`、`GeminiTranscribeSTTProvider`、`GeminiLiveSTTProvider`、`LocalWhisperProvider` | 按需 16 kHz 单声道 PCM 录音（无常驻预录麦缓冲），本地静音判停与无语音超时，云端优先转写，实验性 Gemini Live WebSocket 客户端与熔断器，仅限回环地址（loopback）的本地 Whisper 支持，可选 `.appleNative` 端侧识别。 |
| **界面感知层** | `AXTreeExtractor`、`VisionOCR`、`PerceptionCompiler`、`ElementRanker`、`ElementPages`、`ScreenCapturer`、`ImageHasher` | 带 `0.15s` 超时保护的 AX 树提取、Apple Vision 本地 OCR、Set-of-Mark（SoM）元素融合与意图排序分页、基于 `SCScreenshotManager` 的按需截屏、黑屏帧校验（`ScreenFrameValidator`）与 dHash 去重。 |
| **路由与核心层** | `LocalFastPath`、`RecipeCache`、`SilentCommandPipeline`、`MultiStepExecutionCoordinator`、`TaskPlanProtocol`、`ActionJournal`、`TurnLatency`、`TurnLatencyStats`、`AppConfig`、`SecretStore`、`SecretFileStore` | 常见打开应用 / 网页 / 搜索指令的 0-Token 本地快路径，基于 `BundleID + Intent` 的本地配方缓存，钥匙串 / `0600` 权限 `secrets.json` / 环境变量三级密钥解析，单轮耗时埋点与分析脚本（`scripts/bench_latency.swift`）。 |
| **执行与安全层** | `ActionExecutor`、`ExecutionSafetyPolicy`、`AppAdapter`、`WeChatRecipe` | 按元素 ID 点击、快捷键、文本输入、本地 OCR 闭环滚动（`scrollUntilText`）、Safe Mode 输入硬锁、分级按钮风险拦截、终端 / 粘贴 / 破坏性命令校验、非预期应用切换二次确认。 |
| **AI 规划层** | `AIProvider`（`GeminiProvider`、`OpenAICompatibleProvider`、`CLIBridgeProvider`） | 约束纯 JSON 动作数组输出、有界重试与总超时预算、模型健康度冷却与自动降级切换。 |
| **浮层 UI** | `OverlayPanelController`、`OverlayCanvasView`、`OverlayState`、`NotchCapsuleController`、`CoordinateMapper` | 不抢焦点的透明覆盖层（已从 ScreenCaptureKit 排除）与刘海状态胶囊提示。 |
| **单元测试** | `Tests/AeroClickTests` 下共 28 个 Swift Testing 测试套件 | **本地实跑 `swift test` 通过 303 个测试（28 个套件）。** 注：单测覆盖状态机、路由、安全策略、感知编译及 Mock 网络传输，不能等同于真机 GUI 实测稳定性。 |

运行时零第三方依赖：纯 Swift 6（`swift-tools-version: 6.0`），仅调用 Apple 系统框架。

## 为什么停止单人维护与核心架构问题

单人继续打补丁已经无法解决下面 3 个结构性硬伤：

### 1. 端到端延迟过高（串行链路的结构性瓶颈）
一旦指令未命中本地快路径（`LocalFastPath`），就会进入完整的串行链路：

```text
麦克风录音 -> 本地 VAD 判停 -> 云端 STT 转写 -> 云端 LLM 动作规划 -> macOS 辅助功能执行
```

即便做了元素排序裁剪、Prompt 精简、连接预热与超时收紧，VAD 静音等待 + 云端转写往返 + 云端推理往返叠加后，延迟依然无法做到“跟手”。靠局部参数微调很难改变串行云端架构的响应上限。

### 2. 实机错误率高、双端脆弱
线上实机运行时，云端与本机两端的波动会叠加放大：
- **云端侧**：外部模型与转写服务经常出现 HTTP 503、间歇性超时、限流或 WebSocket 断开。
- **macOS 本机侧**：不同应用（原生 App / Electron / Chromium）的 Accessibility 树质量差异极大，执行中途窗口焦点可能漂移，且代码签名变化会导致 TCC 权限（辅助功能 / 录屏 / 麦克风）静默失效。

结果就是：Mock 单元测试全部变绿（303/303），但真机场景的端到端成功率始终难以收敛。

### 3. 触发方式割裂、无法真正常驻
当前只能通过 `CGEventTap` 手动点按或按住 **右 Option** 键触发录音，离真正顺手的免按键交互仍有明显割裂。但如果直接做成常驻开麦监听，又会与 MacBook Air 功耗/发热红线冲突，且在缺乏严格防误唤醒与安全护栏的前提下，很容易引发桌面误操作。

## 诚邀社区协助的方向（Help Wanted）

非常欢迎直接提 Issue、交 PR、发起架构讨论，或者直接 Fork 重构。当前最需要协助的 3 个方向已同步整理为 [`help wanted` Issue](https://github.com/liuye0209/AeroClick/issues?q=is%3Aissue+is%3Aopen+label%3A%22help+wanted%22)：

1. **流式转写 + 端侧路由降延迟**：探索流式 STT 与增量意图解析并行化、引入轻量端侧意图分类/路由减少云端调用，或将界面感知前置到语音结束之前。
2. **状态机与容错恢复重构**：将云端接口故障与本机桌面执行状态彻底解耦，用显式可恢复状态机处理 AX 树异常、窗口焦点漂移及权限异常，提升实机收敛度。
3. **安全可控的常驻免按键唤醒架构**：在兼顾低功耗与低误唤醒率的前提下，设计带严格安全护栏的常驻唤醒/免按键交互方案。

提交规范与工程约束详见 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 快速开始与风险提示

> **风险提示：** 授予辅助功能权限后，AeroClick 会向 macOS 发送真实鼠标点击、键盘输入与快捷键。本项目目前为**实验性开源原型，仅供学习研究与二次开发重构，不建议直接作为日常生产工具使用。**

### 系统要求
- **系统**：macOS 14.2 及以上
- **硬件**：Apple Silicon（`arm64`）
- **工具链**：Swift 6（Xcode 16+ 或 macOS Command Line Tools）
- **API 凭证**：运行时通过环境变量（如 `GEMINI_API_KEY`、`DEEPSEEK_API_KEY`、`ANTHROPIC_API_KEY`）、macOS 钥匙串（`com.local.aeroclick`）或 `~/.config/aeroclick/secrets.json`（必须为 `chmod 600`）读取，仓库内不含任何硬编码密钥。

### 运行测试与编译（无需授系统权限）

```bash
swift test
swift build
```

### 本地签名打包与运行 `.app`

为避免每次重编触发 `cdhash` 漂移导致 macOS TCC 权限反复失效，`scripts/build_app.sh` 明确禁止 ad-hoc（`-`）签名，并统一打包安装到 `~/Applications/AeroClick.app`：

1. 打开 **钥匙串访问** -> **证书助理** -> **创建证书…**
   - 名称填写：`AeroClick Dev`
   - 身份类型：自签名根证书
   - 证书类型：代码签名
   - 在「登录」钥匙串中将该证书的「代码签名」设为 **始终信任**。
2. 运行 `security find-identity -v -p codesigning` 确认证书可见。
3. 执行打包与启动：

```bash
./scripts/build_app.sh
./scripts/run_app.sh
```

如需使用其他本地证书，可通过 `SIGN_IDENTITY="<证书名或40位SHA-1>" ./scripts/build_app.sh` 指定。

### macOS 权限说明
首次启动时，`PermissionGate` 会按 `麦克风 -> 辅助功能 -> 屏幕录制` 顺序串行引导授权：
- **麦克风**：用于按需语音录制（`AudioRecorder`）。
- **辅助功能**：用于右 Option 全局监听、读取 `AXUIElement` 界面树及模拟点击/输入。
- **屏幕录制**：用于按需 `ScreenCaptureKit` 截屏与 Apple Vision 本地 OCR。

用户配置文件位于 `~/.config/aeroclick/config.json`（首次启动自动生成默认模板）。

### 默认模型说明与公开 Gemini API Key 覆盖方式

当前开源快照在 `AppConfig.default`（`Sources/AeroClick/Core/AppConfig.swift`）中保留了开发测试阶段绑定的模型名：
- **动作规划（Planner / LLM）**：`providers.gemini.model` 默认为 `gemini-helium`。若未显式设置 `providers.gemini.fallbackModels`（为 `null`），`GeminiProvider` 还会回退到内部测试模型名（`gemini-3.8-flash`、`gemini-4-hydrogen`）。
- **云端语音转写（Cloud STT）**：`voice.sttModel` 默认为 `gemini-transcribe-1`（可选字段 `voice.sttLiveModel` 默认为 `gemini-transcribe-live-1`，仅在 `voice.enableLiveSTT` 设为 `true` 时生效，默认关闭）。

本快照中**没有**用于覆盖模型 ID 的环境变量，所有模型 ID 均从 `~/.config/aeroclick/config.json` 读取。API Key 的解析严格按以下优先级生效：
1. `~/.config/aeroclick/secrets.json`（必须为 `chmod 600`，除非 `preferSecretsFile` 设为 `false`，否则优先读取 `GEMINI_API_KEY`）
2. macOS 钥匙串（`com.local.aeroclick`）
3. `config.json` 中的直接配置项（`providers.gemini.apiKey` / `voice.sttAPIKey`，支持明文或 `"$ENV_VAR"` / `"${ENV_VAR}"` 引用）
4. `providers.gemini.apiKeyEnv` / `voice.sttAPIKeyEnv` 指定的进程环境变量（默认均为 `GEMINI_API_KEY`；注意从访达直接启动 GUI `.app` 不会继承 `~/.zshrc` 中的环境变量）

使用标准公开 Gemini API Key 运行时，请将以下最小配置写入（或对应修改）`~/.config/aeroclick/config.json`，同时覆盖 `providers.gemini.model`、`providers.gemini.fallbackModels`（显式填公开 `gemini-*` 模型或 `[]`，避免重试时回退到测试模型名）与 `voice.sttModel`：

```json
{
  "activeProvider": "gemini",
  "interactionMode": "execute",
  "providers": {
    "gemini": {
      "apiKeyEnv": "GEMINI_API_KEY",
      "baseURL": "https://generativelanguage.googleapis.com/v1beta",
      "model": "gemini-2.5-flash",
      "fallbackModels": ["gemini-2.5-flash-lite"]
    },
    "openAICompatible": { "apiKeyEnv": "DEEPSEEK_API_KEY", "baseURL": "https://api.deepseek.com/v1", "model": "deepseek-chat" },
    "claude": { "apiKeyEnv": "ANTHROPIC_API_KEY", "baseURL": "https://api.anthropic.com/v1", "model": "claude-sonnet-4-20250514" },
    "cliBridge": { "arguments": ["gemini", "-p"], "executablePath": "/usr/bin/env", "timeoutSeconds": 45 }
  },
  "routing": { "visionProvider": "gemini" },
  "voice": {
    "enableLiveSTT": false,
    "pushToTalkHotkey": "control+option+space",
    "sttAPIKeyEnv": "GEMINI_API_KEY",
    "sttEndpointURL": "https://generativelanguage.googleapis.com/v1beta",
    "sttLanguage": "zh",
    "sttLiveModel": "gemini-2.5-flash",
    "sttModel": "gemini-2.5-flash",
    "sttStrategy": "cloudFirst"
  }
}
```

随后通过 `~/.config/aeroclick/secrets.json`（推荐用于 GUI `.app` 启动）或环境变量提供公开 Gemini API Key：

```bash
mkdir -p ~/.config/aeroclick
printf '{"GEMINI_API_KEY":"your-public-gemini-api-key"}\n' > ~/.config/aeroclick/secrets.json
chmod 600 ~/.config/aeroclick/secrets.json
```

> **STT 协议兼容提示：** 当 `voice.sttEndpointURL` 指向 Gemini（`.../v1beta`）时，`GeminiTranscribeSTTProvider` 会向 `.../models/<sttModel>:generateContent` 发送 `audioTranscriptionConfig`。若你的公开 Gemini Key / 模型不接受该请求体，可将 `voice.sttEndpointURL` 改为任意兼容 OpenAI / Groq 的 `/audio/transcriptions` 接口（同步修改 `voice.sttModel` 与 `voice.sttAPIKeyEnv`），或将 `"sttStrategy"` 改为 `"appleNative"` 使用 macOS 端侧 Apple Speech。

## 开源协议与致谢

- 本项目基于 [MIT License](LICENSE) 开源。
- 部分架构模式参考详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
