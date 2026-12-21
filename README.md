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

| Layer | Implemented Modules | Notes |
| --- | --- | --- |
| **App & Trigger** | `AeroClickApp`, `RightOptionTrigger`, `MenuBarController`, `PermissionManager` (`PermissionGate`), `URLRouter`, `ControlPanelWindowController`, `DiagnosticsService` | Menu-bar app (`LSUIElement`), `CGEventTap` Right Option listener (tap-to-talk and push-to-talk with hold ceiling & debounce), serialized TCC permission prompts, `aeroclick://panel` & `aeroclick://diag/*` routes, redacted diagnostic report export. |
| **Voice & VAD** | `AudioRecorder`, `SilenceEndpointDetector`, `STTProvider`, `GeminiTranscribeSTTProvider`, `GeminiLiveSTTProvider`, `LocalWhisperProvider` | On-demand 16 kHz mono PCM recording (no always-on mic buffer), local silence/no-speech endpointing, cloud-first transcription, experimental Gemini Live WebSocket client with circuit breaker, loopback-only local Whisper support, optional `.appleNative` on-device speech. |
| **Perception** | `AXTreeExtractor`, `VisionOCR`, `PerceptionCompiler`, `ElementRanker`, `ElementPages`, `ScreenCapturer`, `ImageHasher` | `0.15s` timeout-guarded AX tree extraction, Apple Vision OCR, Set-of-Mark (SoM) element fusion & intent ranking, `SCScreenshotManager` on-demand capture with black-frame validation (`ScreenFrameValidator`) and dHash deduplication. |
| **Routing & Core** | `LocalFastPath`, `RecipeCache`, `SilentCommandPipeline`, `MultiStepExecutionCoordinator`, `TaskPlanProtocol`, `ActionJournal`, `TurnLatency`, `TurnLatencyStats`, `AppConfig`, `SecretStore`, `SecretFileStore` | 0-token local fast path for common app/URL/search commands, local `BundleID + Intent` recipe replay, Keychain / `0600` `secrets.json` / env-var secret resolution, turn-level latency logging (`scripts/bench_latency.swift`). |
| **Execution & Safety** | `ActionExecutor`, `ExecutionSafetyPolicy`, `AppAdapter`, `WeChatRecipe` | Element-ID clicking, hotkeys, text input, local OCR `scrollUntilText` loop, Safe Mode input hard lock, tiered button-risk checks, terminal/paste/destructive-command guards, unexpected app-switch confirmation. |
| **AI Providers** | `AIProvider` (`GeminiProvider`, `OpenAICompatibleProvider`, `CLIBridgeProvider`) | Pure-JSON action planning, bounded retry/timeout budgets, model cooldown/fallback rotation. |
| **Overlay UI** | `OverlayPanelController`, `OverlayCanvasView`, `OverlayState`, `NotchCapsuleController`, `CoordinateMapper` | Non-activating transparent overlay panel excluded from ScreenCaptureKit, minimal notch status capsule. |
| **Unit Tests** | 28 Swift Testing suites in `Tests/AeroClickTests` | **`swift test` passes 303 tests across 28 suites.** Note: these test deterministic logic, safety rules, parsers, and mocked transports—they do not validate live macOS GUI execution. |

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

Mocked unit tests stay green (303/303), but real-machine execution still has too high a failure rate to trust without babysitting.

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
- **Credentials**: Provided at runtime via environment variables (e.g. `GEMINI_API_KEY`, `DEEPSEEK_API_KEY`, `ANTHROPIC_API_KEY`), macOS Keychain (`com.local.aeroclick`), or `~/.config/aeroclick/secrets.json` (must be `chmod 600`). No API keys are bundled in this repo.

### Build & Test (No Permissions Required)

```bash
swift test
swift build
```

### Package & Run Locally as a Signed `.app`

To avoid macOS TCC permission resets on every rebuild, `scripts/build_app.sh` intentionally rejects ad-hoc (`-`) signing and installs to `~/Applications/AeroClick.app` using a local self-signed Code Signing certificate (default name: `AeroClick Dev`):

1. Open **Keychain Access** -> **Certificate Assistant** -> **Create a Certificate…**
   - Name: `AeroClick Dev`
   - Identity Type: Self-Signed Root
   - Certificate Type: Code Signing
   - Mark the certificate as **Always Trust** for Code Signing in your `login` keychain.
2. Verify it appears in `security find-identity -v -p codesigning`.
3. Build and launch:

```bash
./scripts/build_app.sh
./scripts/run_app.sh
```

You can override the certificate via `SIGN_IDENTITY="<name or 40-char SHA-1>" ./scripts/build_app.sh`.

### macOS Permissions
On first run, AeroClick guides permissions sequentially (`Microphone -> Accessibility -> Screen Recording`) through `PermissionGate`:
- **Microphone**: Required for voice input capture (`AudioRecorder`).
- **Accessibility**: Required for the Right Option `CGEventTap`, reading `AXUIElement` trees, and synthesizing clicks/keystrokes.
- **Screen Recording**: Required for on-demand `ScreenCaptureKit` capture and Apple Vision OCR.

User config lives at `~/.config/aeroclick/config.json` (auto-created on first launch).

### Default Models & Overriding for Public Gemini API Keys

This snapshot keeps test-bound Gemini model IDs in `AppConfig.default` (`Sources/AeroClick/Core/AppConfig.swift`):
- **Planner (LLM)**: `providers.gemini.model` defaults to `gemini-helium`. If `providers.gemini.fallbackModels` is omitted (`null`), `GeminiProvider` also falls back to internal test IDs (`gemini-3.8-flash`, `gemini-4-hydrogen`).
- **Cloud STT**: `voice.sttModel` defaults to `gemini-transcribe-1` (and optional `voice.sttLiveModel` defaults to `gemini-transcribe-live-1`, only used when `voice.enableLiveSTT` is `true`, which defaults to `false`).

Model IDs are configured **only** in `~/.config/aeroclick/config.json` (there are no model-override environment variables in this snapshot). API keys are resolved in strict priority order:
1. `~/.config/aeroclick/secrets.json` (`chmod 600`, checked first for `GEMINI_API_KEY` unless `preferSecretsFile` is `false`)
2. macOS Keychain (`com.local.aeroclick`)
3. Direct `config.json` value (`providers.gemini.apiKey` / `voice.sttAPIKey`, supporting a literal key or `"$ENV_VAR"` / `"${ENV_VAR}"`)
4. Process environment variable named by `providers.gemini.apiKeyEnv` / `voice.sttAPIKeyEnv` (both default to `GEMINI_API_KEY`; note that launching `.app` from Finder does not inherit `~/.zshrc`)

When running with a standard public Gemini API key, write or update `~/.config/aeroclick/config.json` to override `providers.gemini.model`, `providers.gemini.fallbackModels` (set public `gemini-*` IDs or `[]` so retries do not fall back to test IDs), and `voice.sttModel`:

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

Then provide your key via `~/.config/aeroclick/secrets.json` (recommended for GUI `.app` launches) or the environment:

```bash
mkdir -p ~/.config/aeroclick
printf '{"GEMINI_API_KEY":"your-public-gemini-api-key"}\n' > ~/.config/aeroclick/secrets.json
chmod 600 ~/.config/aeroclick/secrets.json
```

> **STT compatibility note:** When `voice.sttEndpointURL` points to Gemini (`.../v1beta`), `GeminiTranscribeSTTProvider` sends `audioTranscriptionConfig` to `.../models/<sttModel>:generateContent`. If your public Gemini key/model rejects that payload, you can point `voice.sttEndpointURL` to an OpenAI/Groq-compatible `/audio/transcriptions` endpoint (updating `voice.sttModel` and `voice.sttAPIKeyEnv`), or set `"sttStrategy": "appleNative"` to use on-device Apple Speech instead.

## License & Notices

- Licensed under the [MIT License](LICENSE).
- See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for architectural attributions.
