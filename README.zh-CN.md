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

```mermaid
flowchart TD
    RightOptionEventTapController --> SilentCommandPipeline
    SilentCommandPipeline --> AudioRecorder
    AudioRecorder --> SilenceEndpointDetector
    AudioRecorder --> HybridSTTProvider
    HybridSTTProvider --> LocalCommandRouter
    LocalCommandRouter -->|match| ActionExecutor
    LocalCommandRouter -->|miss| RecipeCache
    RecipeCache -->|match| ActionExecutor
    RecipeCache -->|miss| MultiStepExecutionCoordinator
    MultiStepExecutionCoordinator --> PerceptionCompiler
    PerceptionCompiler -->|AX / OCR| ConfiguredAIProviderRouter
    ConfiguredAIProviderRouter -->|look| ScreenCapturer
    ScreenCapturer -->|JPEG| ConfiguredAIProviderRouter
    ConfiguredAIProviderRouter -->|plan| ActionExecutor
    ActionExecutor --> ExecutionSafetyPolicy
```

| 分层 | 已实现模块 | 说明 |
| --- | --- | --- |
| **应用与触发层** | `AeroClickApp`、`RightOptionTrigger`、`MenuBarController`、`PermissionManager`（`PermissionGate`）、`URLRouter`、`ControlPanelWindowController`、`DiagnosticsService` | 菜单栏常驻应用（`LSUIElement`），基于 `CGEventTap` 的右 Option 监听（支持点按 / 按住说话、最长按住上限与去抖），串行 TCC 权限引导，`aeroclick://panel` 与 `aeroclick://diag/*` 诊断路由，脱敏诊断报告导出。 |
| **语音与 VAD 层** | `AudioRecorder`、`SilenceEndpointDetector`、`STTProvider`、`GeminiTranscribeSTTProvider`、`GeminiLiveSTTProvider`、`LocalWhisperProvider` | 按需 16 kHz 单声道 PCM 录音（无常驻预录麦缓冲），本地静音判停与无语音超时，云端优先转写，实验性 Gemini Live WebSocket 客户端与熔断器，仅限回环地址（loopback）的本地 Whisper 支持，可选 `.appleNative` 端侧识别。 |
| **界面感知层** | `AXTreeExtractor`、`VisionOCR`、`PerceptionCompiler`、`ElementRanker`、`ElementPages`、`ScreenCapturer`、`ImageHasher` | 带 `0.15s` 超时保护的 AX 树提取、Apple Vision 本地 OCR、Set-of-Mark（SoM）元素融合与意图排序分页、基于 `SCScreenshotManager` 的按需截屏、黑屏帧校验（`ScreenFrameValidator`）与 dHash 去重。 |
| **路由与核心层** | `LocalFastPath`、`RecipeCache`、`SilentCommandPipeline`、`MultiStepExecutionCoordinator`、`TaskPlanProtocol`、`ActionJournal`、`TurnLatency`、`TurnLatencyStats`、`AppConfig`、`SecretStore`、`SecretFileStore` | 常见打开应用 / 网页 / 搜索指令的 0-Token 本地快路径，基于 `BundleID + Intent` 的本地配方缓存，钥匙串 / `0600` 权限 `secrets.json` / 环境变量三级密钥解析，单轮耗时埋点与分析脚本（`scripts/bench_latency.swift`）。 |
| **执行与安全层** | `ActionExecutor`、`ExecutionSafetyPolicy`、`AppAdapter`、`WeChatRecipe` | 按元素 ID 点击、快捷键、文本输入、本地 OCR 闭环滚动（`scrollUntilText`）、Safe Mode 输入硬锁、分级按钮风险拦截、终端 / 粘贴 / 破坏性命令校验、非预期应用切换二次确认。 |
| **AI 规划层** | `AIProvider`（`GeminiProvider`、`OpenAICompatibleProvider`、`CLIBridgeProvider`） | 约束纯 JSON 动作数组输出、有界重试与总超时预算、模型健康度冷却与自动降级切换。 |
| **浮层 UI** | `OverlayPanelController`、`OverlayCanvasView`、`OverlayState`、`NotchCapsuleController`、`CoordinateMapper` | 不抢焦点的透明覆盖层（已从 ScreenCaptureKit 排除）与刘海状态胶囊提示。 |
| **单元测试** | `Tests/AeroClickTests` 下共 28 个 Swift Testing 测试套件 | **本地实跑 `swift test` 通过 305 个测试（28 个套件）。** 注：单测覆盖状态机、路由、安全策略、感知编译及 Mock 网络传输，不能等同于真机 GUI 实测稳定性。 |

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

结果就是：Mock 单元测试全部变绿（305/305），但真机场景的端到端成功率始终难以收敛。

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

### 路径 A · 编译、测试与文本 Dry-Run，无需云端密钥

在仓库根目录执行以下命令。编译和单测无需授予桌面权限。

```bash
swift build
swift test
```

文本 Dry-Run 和两条语音路径都使用下方的签名应用。首次启动会创建 `~/.config/aeroclick/config.json`。若加载失败，应用会锁定在 `guideOnly`，请修复文件后重启。

#### 本地签名打包与运行 `.app`

为避免每次重编触发 `cdhash` 漂移导致 macOS TCC 权限反复失效，`scripts/build_app.sh` 明确禁止 ad-hoc（`-`）签名，并统一打包安装到 `~/Applications/AeroClick.app`：

1. 打开 **钥匙串访问** -> **证书助理** -> **创建证书…**
   - 名称填写：`AeroClick Dev`
   - 身份类型：自签名根证书
   - 证书类型：代码签名
   - 在「登录」钥匙串中将该证书的「代码签名」设为 **始终信任**。
2. 运行 `security find-identity -v -p codesigning` 确认证书可见。
3. 一步完成打包与启动。

```bash
./scripts/run_app.sh
```

指定其他签名身份时请执行 `SIGN_IDENTITY="<40-char SHA-1>" ./scripts/run_app.sh`。仅打包、不启动时单独执行 `./scripts/build_app.sh`。

#### 权限与首次验证

1. 从菜单栏选择「打开控制面板 (AeroClick Panel)」进入状态与诊断面板，或执行 `open "aeroclick://panel"`。
2. 依次授予麦克风、辅助功能、屏幕录制权限。若右 Option 仍无法触发，通过「输入监控设置」在系统设置 → 隐私与安全性中排查输入监控。
3. 点击「写入待复验并重启 AeroClick」，重启后复验权限。
4. 在面板中输入 `打开微信`，点击「执行 Dry-Run」，确认命中本地规则。此操作不会启动微信或模拟输入。

### 路径 B · Apple Native STT 与本地快路径，无需云端密钥

在自动生成的配置中将 `voice.sttStrategy` 设为 `"appleNative"`，保留其他必填字段。重启后按提示授予语音识别权限，并选择系统支持端侧识别的语言。点按右 Option，说「打开 Safari」。在 `execute` 模式下会实际尝试打开 Safari。未命中本地路由的指令仍可能需要云端规划。

### 路径 C · 云端 STT 与云端 Planner

请提供密钥，并参考 [Gemini API 官方模型目录](https://ai.google.dev/gemini-api/docs/models)选择公开可用的模型。开发阶段使用的默认模型为规划 `gemini-helium`、转写 `gemini-transcribe-1` 和可选的实时转写 `gemini-transcribe-live-1`（默认关闭）。实际可用性取决于账户、地区与 API 支持情况。

编辑 `~/.config/aeroclick/config.json`，分别替换规划与转写模型占位符。启用 Live 前再填入兼容的实时模型 ID。保留 `fallbackModels` 为 `[]` 可避免自动回退到开发阶段的模型。`pushToTalkHotkey` 是必填的历史保留字段，当前版本不生效，实际触发键为右 Option。

```json
{
  "activeProvider": "gemini",
  "interactionMode": "execute",
  "providers": {
    "gemini": {
      "apiKeyEnv": "GEMINI_API_KEY",
      "baseURL": "https://generativelanguage.googleapis.com/v1beta",
      "model": "<PUBLIC_PLANNER_MODEL_ID>",
      "fallbackModels": []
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
    "sttLiveModel": "<PUBLIC_LIVE_STT_MODEL_ID>",
    "sttModel": "<PUBLIC_STT_MODEL_ID>",
    "sttStrategy": "cloudFirst"
  }
}
```

**STT 兼容性提醒**：Gemini 转写会向 `generateContent` 发送 `audioTranscriptionConfig`。请确认模型支持该请求体，否则使用路径 B，或将 `voice.sttEndpointURL` 改为以 `/audio/transcriptions` 结尾的 OpenAI/Groq 兼容接口，并同步修改 `voice.sttModel` 和 `voice.sttAPIKeyEnv`。

#### 密钥配置

对于 `GEMINI_API_KEY`，除非 `preferSecretsFile` 为 false，应用会优先读取 `secrets.json`，然后依次检查钥匙串（`com.local.aeroclick`）、配置值或环境变量引用、指定的进程环境变量。从访达启动不会继承 `~/.zshrc`。请在编辑器中输入密钥，避免写入 Shell 历史。

```bash
mkdir -p ~/.config/aeroclick
chmod 700 ~/.config/aeroclick
(
  umask 077
  touch ~/.config/aeroclick/secrets.json
)
chmod 600 ~/.config/aeroclick/secrets.json
nano ~/.config/aeroclick/secrets.json
```

在编辑器中替换占位符。若已有 `secrets.json`，请手动合并字段，不要整体覆盖。

```json
{
  "GEMINI_API_KEY": "<YOUR_API_KEY>"
}
```

**修改 `config.json` 或 `secrets.json` 后，请完全退出并重启 AeroClick。当前版本不支持配置热加载。**

## 数据流向与隐私边界

| 数据 | 处理方式 |
| --- | --- |
| 麦克风音频 | 默认发送至配置的云端 STT 服务。 |
| AX / OCR | 在本地提取。云端规划会发送部分界面文字，包括窗口上下文。 |
| 截图 | 按需采集，显式 `look` 请求可能上传 JPEG。 |
| 本地快路径 | 命中后跳过 Planner。0-Token 仅指路由与执行阶段，语音输入仍可能已先经过云端 STT。 |
| 麦克风自检录音 | 保存至 `~/Library/Logs/AeroClick/last.wav`。 |
| API Key | 从本地文件、钥匙串或环境变量解析。 |

报告漏洞前请阅读[安全政策](SECURITY.md)。

## 开源协议与致谢

- 本项目基于 [MIT License](LICENSE) 开源。
- 部分架构模式参考详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
