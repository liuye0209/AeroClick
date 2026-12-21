# Changelog

All notable changes to this project will be documented in this file.

## [v0.1.0-alpha] - 2026-12-21

### Status
- Initial public open-source snapshot of AeroClick as an **experimental prototype** (`Maintenance Paused / Seeking Contributors`).

### Included in This Snapshot
- **Native Swift 6 macOS Prototype**: Pure SwiftPM package (`macOS 14.2+`, Apple Silicon) with zero third-party runtime dependencies.
- **Voice Trigger & Capture**: `RightOptionTrigger` (`CGEventTap` tap-to-talk / push-to-talk with hold ceiling and debounce), on-demand `AudioRecorder` (16 kHz mono PCM, audio route-loss monitoring), and local `SilenceEndpointDetector` (VAD silence endpointing and no-speech timeout).
- **STT & AI Routing**: Cloud-first Gemini transcription (`GeminiTranscribeSTTProvider`, experimental `GeminiLiveSTTProvider`), loopback-only `LocalWhisperProvider`, optional `.appleNative` on-device speech, and `AIProvider` (`GeminiProvider` with model cooldown/fallback, `OpenAICompatibleProvider`, `CLIBridgeProvider`).
- **Local Perception & Fast Paths**: `LocalFastPath` (0-token local app/URL/search execution), `RecipeCache` (`BundleID + Intent` macro replay), timeout-guarded `AXTreeExtractor` (`0.15s`), `VisionOCR`, `PerceptionCompiler` (Set-of-Mark fusion), `ElementRanker`/`ElementPages`, and `ScreenCapturer` (`SCScreenshotManager` with black-frame validation and dHash deduplication).
- **Execution & Guardrails**: `ActionExecutor` (SoM element clicks, hotkeys, text input, local OCR scroll loop, Safe Mode lock), `ExecutionSafetyPolicy` (tiered button risk, terminal/paste/destructive-command checks, unexpected app-switch confirmation), `PermissionGate` (serialized TCC flow), and one-page diagnostics (`ControlPanelWindowController`, `DiagnosticsService`).
- **Tests & Hygiene**: 303 unit tests across 28 Swift Testing suites passing under `swift test`; privacy audit completed with no hardcoded secrets or local user paths.

### Known Limitations
- High structural end-to-end latency on the serial cloud voice-to-action path.
- High real-machine error rate under cloud API instability and macOS Accessibility/focus/TCC edge cases.
- Manual Right Option trigger only; no low-power hands-free wake architecture yet.
