# AeroClick Engineering Rules (AGENTS.md)

## 1. Identity & Packaging
- **Unified Naming**: Package, executable target, and Swift module are all named **`AeroClick`**.
- **Bundle ID**: Fixed as `com.local.aeroclick` (never change, to preserve macOS TCC Accessibility / Screen Recording / Microphone grants).
- **User Config Path**: `~/.config/aeroclick/config.json` (API keys must be read from environment variables or user config at runtime — never hardcoded in source or committed).
- **Build System**: **Pure SwiftPM (`Package.swift`) only.** Never generate or commit `.xcodeproj` or `.xcworkspace`.
- **Target Platform**: `macOS 14.2+`, ARM64 native (`Apple Silicon`), Swift 6 strict concurrency (`0` warnings, `0` errors).
- **Distribution / Local Run**: Always package via `scripts/run_app.sh` into `dist/AeroClick.app` with complete `Info.plist` permission descriptions and ad-hoc signing (`codesign --force --deep --sign -`).

## 2. Fanless MacBook Air Thermal & Memory Redlines
- **No Resident Heavy Local Models**: Never bundle or keep resident local Whisper large models, local LLMs, or heavy local TTS engines in-process.
- **Idle Budget**: Resident memory **< 80 MB**, idle CPU **< 2%**, sustained idle GPU **0%**.
- **Release-on-Complete**: Screenshot buffers (`CGImage`/`Data`), audio PCM buffers, and AX UI tree snapshots must be released immediately after each request finishes.
- **Non-Blocking Event Taps**: Global `CGEvent` tap callbacks must never block, do I/O, or hold locks — perform millisecond-level state checks only and dispatch work asynchronously via `Task`.

## 3. Core Architecture Constraints
- **Swift 6 Concurrency Hygiene**: All AppKit (`NSApplication`, `NSPanel`, `NSStatusItem`) and SwiftUI state mutations must be `@MainActor`-isolated; cross-actor DTOs and geometry types must conform to `Sendable`.
- **Overlay Isolation**: Overlay `NSPanel` must stay `isOpaque = false`, `.clear`, `.nonactivatingPanel`, `ignoresMouseEvents = true` by default (switchable to `false` only in Annotation Mode), and excluded from `ScreenCaptureKit` via `SCContentFilter`.
- **Four-Tier Token-Saver Pipeline**:
  - Tier 1 (Default, 0 image tokens): `AXUIElement` interactive UI tree compression.
  - Tier 2 (On-demand vision): `ScreenCaptureKit` ROI capture (excluding AeroClick overlay) scaled to ≤ 1024 px long edge, JPEG 70%, gated by fast perceptual hash (dHash).
  - Tier 3 (Action Batching): Structured JSON short action sequences (`point`/`box`/`arrow`/`click`/`type`/`hotkey`), with `Guide Only` vs `Authorized Execute` switch and non-intrusive confirmation before high-risk actions.
  - Tier 4 (Prompt Caching): Static System Prompt + JSON Schema pinned at top; dynamic AX tree / transcript / screenshot appended to latest user message with short sliding window (4–6 turns).
- **Voice Pipeline (Option A — Cloud-First)**:
  - Cloud-first: Gemini native audio direct pass-through + OpenAI-compatible `/audio/transcriptions` (e.g., Groq Whisper / relay) for fast zh/en/ja auto-detection.
  - Fallback: macOS `SFSpeechRecognizer` when no cloud key is configured.
  - Language Lock: Match user language strictly (`zh` / `en` / `ja`) in text, `"lang"` JSON field, and TTS voice.
  - TTS: `TTSProvider` protocol with Fish Audio / CosyVoice cloud cloning adapters + zero-cost `AVSpeechSynthesizer` (and optional Edge-TTS) fallback.

## 4. Development & Verification Discipline
- Keep third-party dependencies minimal (prefer Apple system frameworks: AppKit, SwiftUI, ApplicationServices, ScreenCaptureKit, AVFoundation, Speech, Accelerate, CryptoKit).
- Follow TDD for pure logic modules (`CoordinateMapper`, `AppConfig`, `AssistantState`, AX tree compressor, dHash, JSON action parser, router).
- Before claiming any milestone done, run and verify fresh output of:
  1. `swift test`
  2. `swift build`
  3. `./scripts/run_app.sh --build-only` (and `codesign --verify --deep --strict dist/AeroClick.app`)
