# AeroClick Design Specification

**Date:** 2026-12-16
**Target Platform:** macOS 14.2+ (Apple Silicon / ARM64 native, Swift 6 strict concurrency)
**Identity:** Module/Executable `AeroClick`, Bundle ID `com.local.aeroclick`, Config `~/.config/aeroclick/config.json`

---

## 1. Intent & Goals
Build a lightweight, native macOS desktop AI visual guidance & control assistant inspired by HeyClicky / Skydive, engineered specifically for fanless Apple Silicon MacBook Air machines.

- **Primary Goals:**
  1. Menu-bar-only (`LSUIElement` / `.accessory`) resident app with zero Dock clutter and a click-through full-screen transparent Overlay (`NSPanel` + SwiftUI) capable of Bezier cursor flight, arrival ripples, highlight boxes, directional arrows, notch-safe floating subtitles, and switchable annotation mode.
  2. Ultra-low-token four-tier perception & execution pipeline: `AXUIElement` compressed UI tree first (0 image tokens), `ScreenCaptureKit` ROI capture (excluding AeroClick overlay, ≤1024px, JPEG 70%, dHash deduplicated) only on demand, batched JSON actions with `Guide Only` / `Authorized Execute` modes, and prompt-cache-friendly message structure.
  3. Pluggable `AIProvider` + `ModelRouter` supporting OpenAI-compatible endpoints, Gemini native (including direct audio+image), Claude native (with prompt caching headers), and local `CLIBridgeProvider` (Gemini CLI / Claude Code / Codex CLI) to reuse existing subscriptions.
  4. Low-power dual-mode voice pipeline (Push-to-Talk hotkey + extensible `WakeWordEngine` protocol) using **Option A (Cloud-First STT)**: Gemini native audio pass-through or OpenAI-compatible `/audio/transcriptions` (e.g., Groq Whisper / relay) for fast `zh`/`en`/`ja` auto-detection, falling back to macOS `SFSpeechRecognizer` when unconfigured; strict language-locked replies (`"lang": "zh" | "en" | "ja"`) + `TTSProvider` (Fish Audio / CosyVoice + native `AVSpeechSynthesizer` / optional Edge-TTS).
- **Non-Goals / Anti-Goals:**
  - No `.xcodeproj` or Xcode project generation (pure SwiftPM only).
  - No resident heavy local models (Whisper large, local LLM, heavy local TTS).
  - No continuous video/screen streaming to LLMs.
  - No blocking I/O or lock contention inside `CGEvent` tap callbacks.

## 2. Architecture & Module Map

```text
AeroClick/
├── Package.swift                  # Swift 6.0, macOS 14.2+, zero third-party deps
├── AGENTS.md                      # Enforced repo-level engineering & thermal redlines
├── scripts/run_app.sh             # swift build + .app bundle + Info.plist + ad-hoc codesign
├── Sources/AeroClick/
│   ├── App/                       # AeroClickApp (@main), AppDelegate, MenuBarController, PermissionManager
│   ├── Overlay/                   # CoordinateMapper, OverlayState, OverlayPanelController, OverlayCanvasView
│   ├── Core/                      # AppConfig, AssistantState (state machine), MemoryMonitor
│   ├── Perception/                # [M2] AXTreeExtractor, AXTreeCompressor, ScreenCaptureService, PerceptualHash
│   ├── Executor/                  # [M2] ActionSchema, CGEventExecutor, SafetyGuard
│   ├── AI/                        # [M3] AIProvider, OpenAICompatible/Gemini/Claude/CLIBridge, ModelRouter, PromptBuilder
│   └── Voice/                     # [M4] GlobalHotkeyTap, AudioRecorderVAD, WakeWordEngine, STTProvider, TTSProvider
└── Tests/AeroClickTests/          # Swift Testing / XCTest suites for all pure logic modules
```

## 3. Hard Performance & Concurrency Constraints
- **Idle Budget:** < 80 MB RSS, < 2% CPU, 0% sustained GPU (no permanent timers or active audio/capture streams in `.idle`).
- **Release-on-Complete:** Capture `CGImage`/JPEG `Data`, PCM audio buffers, and AX snapshots are scoped to a single turn and discarded upon completion.
- **Swift 6 Concurrency:** Zero warnings/errors under Swift 6 language mode. UI/AppKit controllers are `@MainActor`; cross-boundary models (`DisplayBounds`, `NormalizedPoint`, `NormalizedRect`, `AppConfig`, `AssistantPhase`, actions) are `Sendable` value types.
- **Coordinate System Contract (`CoordinateMapper`):**
  - Global AX/CG/ScreenCaptureKit origin: top-left of primary display, Y grows downward.
  - Global AppKit (`NSScreen.frame`) origin: bottom-left of primary display, Y grows upward.
  - Conversion across all displays (including negative multi-monitor coordinates): `y_ax = primaryScreenHeight - y_appkit`.
  - Normalized AI space: `0...1000` on both axes relative to the target display's full bounds (clamped safely on out-of-range model outputs), plus notch-aware `safeTopInset` clamping for floating HUD/subtitles.

## 4. Phased Delivery Milestones
- **Milestone 1 (Foundation, Invisible Glass Overlay & Packaging):** `Package.swift`, `CoordinateMapper` (TDD), `AppConfig` (TDD), `AssistantState` (TDD), `OverlayPanelController` + `OverlayCanvasView` (Bezier cursor, ripple, box, arrow, notch-safe subtitle, annotation mode toggle), `PermissionManager`, `MenuBarController`, `AeroClickApp`, and `scripts/run_app.sh` with ad-hoc signing.
- **Milestone 2 (Four-Tier Perception & Safe Action Executor):** `AXUIElement` tree extractor & compact indexed serializer, `ScreenCaptureKit` ROI capture excluding AeroClick overlay + JPEG ≤1024px + dHash deduplication, JSON action schema & batching `CGEvent` executor with `Guide Only` / `Authorized Execute` + high-risk confirmation.
- **Milestone 3 (Multi-AI Router & Subscription CLI Bridge):** `AIProvider`, `OpenAICompatibleProvider`, `GeminiProvider` (native audio+image), `ClaudeProvider` (prompt caching headers), `CLIBridgeProvider`, `ModelRouter`, static prompt-cache builder, and 4–6 turn sliding window.
- **Milestone 4 (Voice Pipeline & Full End-to-End Loop):** Non-blocking `CGEvent` Push-to-Talk hotkey tap, `AVAudioEngine` + VAD recorder, `WakeWordEngine` protocol, Cloud-first STT (Gemini audio / OpenAI `/audio/transcriptions`) + `SFSpeechRecognizer` fallback, `TTSProvider` (Fish Audio, CosyVoice, `AVSpeechSynthesizer`, Edge-TTS), and end-to-end orchestrator.
