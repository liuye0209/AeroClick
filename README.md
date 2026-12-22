English | [简体中文](README.zh-CN.md)

# AeroClick

> **Status: Experimental Prototype — Maintenance Paused / Seeking Contributors**
>
> AeroClick is a native macOS (Swift 6) voice-triggered desktop automation prototype. I have paused solo bug-fixing because its remaining bottlenecks are architectural, not incremental. The full source code is published here so anyone interested can inspect it, open issues, submit PRs, or fork and redesign the core pipeline.

## What AeroClick Is (and Is Not)

AeroClick explores a "silent direct-control" macOS assistant: no TTS voice replies, no chat sidebar, and no bundled heavy local LLMs—just voice capture, lightweight UI perception (Accessibility tree + Apple Vision OCR fused into Set-of-Mark IDs), a compact JSON action plan, and direct macOS UI execution with safety guardrails.

It is **not** a finished desktop assistant and **not** reliable enough for daily production use.

## Current Implementation (Codebase Snapshot)

Everything below reflects what actually exists in `Sources/AeroClick` and `Tests/AeroClickTests` today:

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

| Layer | Implemented Modules | Notes |
| --- | --- | --- |
| **App & Trigger** | `AeroClickApp`, `RightOptionTrigger`, `MenuBarController`, `PermissionManager` (`PermissionGate`), `URLRouter`, `ControlPanelWindowController`, `DiagnosticsService` | Menu-bar app (`LSUIElement`), `CGEventTap` Right Option listener (tap-to-talk and push-to-talk with hold ceiling & debounce), serialized TCC permission prompts, `aeroclick://panel` & `aeroclick://diag/*` routes, redacted diagnostic report export. |
| **Voice & VAD** | `AudioRecorder`, `SilenceEndpointDetector`, `STTProvider`, `GeminiTranscribeSTTProvider`, `GeminiLiveSTTProvider`, `LocalWhisperProvider` | On-demand 16 kHz mono PCM recording (no always-on mic buffer), local silence/no-speech endpointing, cloud-first transcription, experimental Gemini Live WebSocket client with circuit breaker, loopback-only local Whisper support, optional `.appleNative` on-device speech. |
| **Perception** | `AXTreeExtractor`, `VisionOCR`, `PerceptionCompiler`, `ElementRanker`, `ElementPages`, `ScreenCapturer`, `ImageHasher` | `0.15s` timeout-guarded AX tree extraction, Apple Vision OCR, Set-of-Mark (SoM) element fusion & intent ranking, `SCScreenshotManager` on-demand capture with black-frame validation (`ScreenFrameValidator`) and dHash deduplication. |
| **Routing & Core** | `LocalFastPath`, `RecipeCache`, `SilentCommandPipeline`, `MultiStepExecutionCoordinator`, `TaskPlanProtocol`, `ActionJournal`, `TurnLatency`, `TurnLatencyStats`, `AppConfig`, `SecretStore`, `SecretFileStore` | 0-token local fast path for common app/URL/search commands, local `BundleID + Intent` recipe replay, Keychain / `0600` `secrets.json` / env-var secret resolution, turn-level latency logging (`scripts/bench_latency.swift`). |
| **Execution & Safety** | `ActionExecutor`, `ExecutionSafetyPolicy`, `AppAdapter`, `WeChatRecipe` | Element-ID clicking, hotkeys, text input, local OCR `scrollUntilText` loop, Safe Mode input hard lock, tiered button-risk checks, terminal/paste/destructive-command guards, unexpected app-switch confirmation. |
| **AI Providers** | `AIProvider` (`GeminiProvider`, `OpenAICompatibleProvider`, `CLIBridgeProvider`) | Pure-JSON action planning, bounded retry/timeout budgets, model cooldown/fallback rotation. |
| **Overlay UI** | `OverlayPanelController`, `OverlayCanvasView`, `OverlayState`, `NotchCapsuleController`, `CoordinateMapper` | Non-activating transparent overlay panel excluded from ScreenCaptureKit, minimal notch status capsule. |
| **Unit Tests** | 28 Swift Testing suites in `Tests/AeroClickTests` | **`swift test` passes 305 tests across 28 suites.** Note: these test deterministic logic, safety rules, parsers, and mocked transports—they do not validate live macOS GUI execution. |

Zero third-party runtime dependencies: pure Swift 6 (`swift-tools-version: 6.0`) using Apple system frameworks only.

## Why I Stopped & Known Architectural Bottlenecks

Solo iteration hit diminishing returns on three structural problems that cannot be patched away locally:

### 1. Structural End-to-End Latency
Outside the local fast path (`LocalFastPath`), a voice command travels through a serial chain:

```text
Audio Capture -> Local VAD Endpointing -> Cloud STT -> Cloud LLM Planning -> macOS AX/Input Execution
```

Even with element ranking, prompt trimming, connection prewarming, and timeout caps, stacking VAD wait time + cloud transcription RTT + cloud reasoning RTT makes non-local interactions feel sluggish. Local micro-optimizations cannot make a fundamentally serial cloud loop feel responsive.

### 2. High Real-World Error Rate & Dual-End Fragility
Reliability fails from both ends at once:
- **Upstream volatility**: External STT/LLM endpoints frequently introduce HTTP 503s, transient timeouts, quota/rate limits, or WebSocket drops.
- **macOS desktop fragility**: Accessibility trees vary wildly across native, Electron, and Chromium apps; window focus can shift mid-turn; and macOS TCC grants (Accessibility, Screen Recording, Microphone) silently break whenever code-signing identity drifts.

Mocked unit tests stay green (305/305), but real-machine execution still has too high a failure rate to trust without babysitting.

### 3. Fragmented Trigger & No True Always-On Mode
Voice capture is gated behind manually tapping or holding the **Right Option** key via `CGEventTap`. That works for experiments, but breaks flow for real hands-free desktop control. At the same time, naive always-on microphone listening conflicts with MacBook Air battery/thermal budgets and creates serious false-trigger risks when paired with real desktop click/keyboard automation.

## Help Wanted

Community issues, PRs, RFCs, and complete forks are welcome. The three highest-value directions are tracked under [`help wanted` issues](https://github.com/liuye0209/AeroClick/issues?q=is%3Aissue+is%3Aopen+label%3A%22help+wanted%22):

1. **Streaming Transcription + On-Device Routing (Latency)**: Overlap streaming STT with incremental intent detection, add a lightweight on-device classifier/router before cloud planning, or redesign perception to run ahead of speech completion.
2. **Fault-Tolerant State Machine & AX Recovery (Reliability)**: Decouple provider instability from desktop execution with an explicit recoverable state machine, better focus/window verification, and resilient AX/OCR fallback handling.
3. **Safe, Low-Power Hands-Free Wake Architecture (Triggering)**: Design an always-on or wake-word front end with low idle power draw, strict false-wake filtering, and fail-closed safety guardrails before any UI input fires.

See [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines and repository constraints.

## Quick Start & Risk Notice

> **Warning:** AeroClick can synthesize real macOS mouse clicks, keystrokes, and shortcuts when granted Accessibility permission. This repository is an **experimental prototype intended for research, architecture study, and secondary development—do not rely on it as a daily production tool.**

### Requirements
- **OS**: macOS 14.2 or later
- **Hardware**: Apple Silicon (`arm64`)
- **Toolchain**: Swift 6 (Xcode 16+ or macOS Command Line Tools)

### A. Build, test and try a text Dry-Run without a cloud key

From the repository root, run these commands without granting desktop permissions.

```bash
swift build
swift test
```

For the text Dry-Run and both voice paths, use the signed app below. First launch creates `~/.config/aeroclick/config.json`. If loading fails, AeroClick locks into `guideOnly`. Repair the file and restart.

#### Package & Run Locally as a Signed `.app`

To avoid macOS TCC permission resets on every rebuild, `scripts/build_app.sh` intentionally rejects ad-hoc (`-`) signing and installs to `~/Applications/AeroClick.app` using a local self-signed Code Signing certificate (default name: `AeroClick Dev`):

1. Open **Keychain Access** -> **Certificate Assistant** -> **Create a Certificate…**
   - Name: `AeroClick Dev`
   - Identity Type: Self-Signed Root
   - Certificate Type: Code Signing
   - Mark the certificate as **Always Trust** for Code Signing in your `login` keychain.
2. Verify it appears in `security find-identity -v -p codesigning`.
3. Build and launch in one step.

```bash
./scripts/run_app.sh
```

To select a different signing identity, run `SIGN_IDENTITY="<40-char SHA-1>" ./scripts/run_app.sh`. For packaging alone, run `./scripts/build_app.sh`.

#### Permissions and first check

1. From the menu bar, select **打开控制面板 (AeroClick Panel)** to open status and diagnostics, or run `open "aeroclick://panel"`.
2. Grant Microphone, Accessibility and Screen Recording in that order. If Right Option still fails, check Input Monitoring under System Settings → Privacy & Security using **输入监控设置**.
3. Click **写入待复验并重启 AeroClick** to restart and recheck permissions.
4. In the panel, enter `打开微信` and click **执行 Dry-Run**. Look for a local match without launching the app or executing input.

### B. Apple Native STT and local commands without a cloud key

In the generated config, set `voice.sttStrategy` to `"appleNative"` and keep the other required fields. Restart, grant Speech Recognition when prompted and use a language supported on-device. Tap Right Option and say `打开 Safari`. In `execute` mode this can actually open Safari. Commands that miss local routes may still require a cloud planner.

### C. Cloud STT and cloud planning

Supply a key and choose public models from the [Gemini API model catalog](https://ai.google.dev/gemini-api/docs/models). The development defaults are `gemini-helium` for planning, `gemini-transcribe-1` for STT and `gemini-transcribe-live-1` for optional Live STT (off by default). Availability depends on your account, region and API support.

Edit `~/.config/aeroclick/config.json`. Replace the planner and STT placeholders separately. Set a compatible Live ID before enabling Live. Keep `fallbackModels` as `[]` to avoid automatic fallback to development models. Keep the required legacy `pushToTalkHotkey` field. It has no effect in this version. Right Option is the actual trigger.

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

**STT compatibility.** Gemini STT sends `audioTranscriptionConfig` to `generateContent`. Check that the chosen model supports this payload. Otherwise use path B or set `voice.sttEndpointURL` to an OpenAI/Groq-compatible endpoint ending in `/audio/transcriptions` and update `voice.sttModel` and `voice.sttAPIKeyEnv`.

#### Credentials

For `GEMINI_API_KEY`, the app checks `secrets.json` first unless `preferSecretsFile` is false, then Keychain (`com.local.aeroclick`), the configured value or environment reference, and finally the named process environment variable. Finder launches do not inherit `~/.zshrc`. Use an editor to keep keys out of shell history.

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

Replace the placeholder in the editor. If the file already exists, merge the field manually to preserve other entries.

```json
{
  "GEMINI_API_KEY": "<YOUR_API_KEY>"
}
```

**Fully quit and restart AeroClick after editing `config.json` or `secrets.json`. This version does not reload settings automatically.**

## Data flow and privacy

| Data | Handling |
| --- | --- |
| Microphone audio | Sent to the configured cloud STT service by default. |
| AX / OCR | Extracted locally. Cloud planning sends selected UI text, including window context. |
| Screenshots | Captured on demand. An explicit `look` request may upload a JPEG. |
| Local fast path | A match skips planning. Zero tokens applies only to routing and execution. Voice may already have used cloud STT. |
| Microphone self-test | Saved to `~/Library/Logs/AeroClick/last.wav`. |
| API keys | Resolved from local files, Keychain or environment variables. |

See the [security policy](SECURITY.md) before reporting a vulnerability.

## License & Notices

- Licensed under the [MIT License](LICENSE).
- See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for architectural attributions.
