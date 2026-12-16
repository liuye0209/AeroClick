# AeroClick Milestone 1 Implementation Plan

> **For agentic workers:** Execute Milestone 1 task-by-task using strict TDD (`test-driven-development`) and verify with `verification-before-completion` before claiming completion.

**Goal:** Deliver a compilable, unit-tested, ad-hoc-signed `AeroClick.app` (Milestone 1) featuring unified `AeroClick` SwiftPM packaging, verified multi-monitor/notch `CoordinateMapper`, JSON/env `AppConfig`, core `AssistantState` machine, menu-bar-only `AppDelegate`, click-through transparent `NSPanel` + SwiftUI overlay with live demo animations, and `scripts/run_app.sh`.

**Architecture:** Pure SwiftPM executable package (`AeroClick`, Swift 6.0, macOS 14.2+) with zero third-party dependencies. Pure domain logic (`CoordinateMapper`, `AppConfig`, `AssistantState`) lives in `Sendable` value types covered by unit tests via `@testable import AeroClick`; AppKit/SwiftUI UI (`OverlayPanelController`, `OverlayCanvasView`, `MenuBarController`, `PermissionManager`) is strictly `@MainActor`-isolated.

**Tech Stack:** Swift 6.4.2 (SwiftPM, `swift-tools-version: 6.0`), AppKit, SwiftUI, ApplicationServices, CoreGraphics, AVFoundation, Swift Testing (`import Testing`).

**Spec:** `docs/superpowers/specs/2026-12-16-aeroclick-design.md`

## Global Constraints
- Unified module, target, and executable name: `AeroClick`
- Fixed Bundle ID: `com.local.aeroclick`
- Config path: `~/.config/aeroclick/config.json` (secrets resolved via env vars, never hardcoded)
- Pure SwiftPM (`Package.swift`) only; zero `.xcodeproj` files; zero third-party dependencies
- Platform floor: `macOS 14.2+` (ARM64 native)
- Swift 6 strict concurrency: 0 warnings, 0 errors
- Idle budget: < 80 MB RSS, < 2% CPU, 0% sustained GPU (no background polling timers in idle)
- Bundling: `scripts/run_app.sh` produces `dist/AeroClick.app` with complete `Info.plist` permission copy and `codesign --force --deep --sign -`

## Review Focus
1. **Out-of-range AI coordinates** (e.g., `(-50, 1200)` or `NaN`): `CoordinateMapper` must clamp normalized coordinates into `0...1000` (and guard against non-finite values) instead of rendering off-screen or crashing.
2. **Multi-monitor negative & vertical offset geometry**: Secondary displays to the left (`x < 0`), below (`y < 0`), or above (`y > primaryHeight`) must round-trip cleanly between Normalized, AX (top-left global), AppKit (bottom-left global), and Overlay local coordinates.
3. **Notch safe-area clamping**: Floating subtitle HUD coordinates near `y = 0` on a notched MacBook display must stay below `safeTopInset`.
4. **Malformed / missing config & unset env vars**: Missing `~/.config/aeroclick/config.json` must cleanly load defaults without throwing; corrupted JSON must surface a typed `AppConfigError`; `${ENV_VAR}` placeholders with unset environment variables must resolve to `nil` (never leaking literal `"$ENV_VAR"` as an API key).
5. **Illegal state transitions & Swift 6 `@MainActor` isolation**: Invalid transitions (e.g., `.idle` -> `.acting` directly without `.thinking` unless explicitly permitted for demo) must be rejected deterministically, and zero `@Sendable`/actor-isolation compiler warnings may appear.

---

### Task 1: SwiftPM Package Scaffold (`Package.swift` + minimal `@main` entrypoint)
**Files:**
- Create: `Package.swift`
- Create: `Sources/AeroClick/App/AeroClickApp.swift`
- Create: `Tests/AeroClickTests/CoordinateMapperTests.swift` (initial failing RED test for Task 2)

**Interfaces:**
- Produces: Executable target `AeroClick` and test target `AeroClickTests` (`@testable import AeroClick`).

- [ ] **Step 1:** Create `Package.swift` (`swift-tools-version: 6.0`, `.macOS("14.2")`, `AeroClick` executableTarget + `AeroClickTests` testTarget) and minimal `@main` `AeroClickApp` stub.
- [ ] **Step 2:** Verify `swift build` compiles cleanly with 0 warnings.

---

### Task 2: `CoordinateMapper` (TDD)
**Files:**
- Create: `Sources/AeroClick/Overlay/CoordinateMapper.swift`
- Test: `Tests/AeroClickTests/CoordinateMapperTests.swift`

**Interfaces:**
- Produces:
  - `struct DisplayBounds: Sendable, Equatable` (`frame: CGRect`, `visibleFrame: CGRect`, `primaryScreenHeight: CGFloat`, `safeTopInset: CGFloat`)
  - `struct NormalizedPoint: Sendable, Equatable` (`x: Double`, `y: Double`, `clamped() -> NormalizedPoint`)
  - `struct NormalizedRect: Sendable, Equatable` (`x: Double`, `y: Double`, `width: Double`, `height: Double`, `clamped() -> NormalizedRect`)
  - `enum CoordinateMapper: Sendable`:
    - `static func axToAppKit(_ point: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint`
    - `static func appKitToAX(_ point: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint`
    - `static func normalizedToAX(_ point: NormalizedPoint, on display: DisplayBounds) -> CGPoint`
    - `static func axToNormalized(_ point: CGPoint, on display: DisplayBounds) -> NormalizedPoint`
    - `static func normalizedToAppKit(_ point: NormalizedPoint, on display: DisplayBounds) -> CGPoint`
    - `static func normalizedToOverlayLocal(_ point: NormalizedPoint, on display: DisplayBounds) -> CGPoint`
    - `static func normalizedRectToOverlayLocal(_ rect: NormalizedRect, on display: DisplayBounds) -> CGRect`
    - `static func normalizedRectToAX(_ rect: NormalizedRect, on display: DisplayBounds) -> CGRect`
    - `static func clampToSafeOverlayLocal(_ point: CGPoint, on display: DisplayBounds, margin: CGFloat) -> CGPoint`

- [ ] **Step 1 (RED):** Write failing tests in `Tests/AeroClickTests/CoordinateMapperTests.swift` covering:
  - Primary screen corners & center (Normalized ↔ AX ↔ AppKit ↔ OverlayLocal).
  - Left-side secondary monitor with negative X and vertical offset (`(-1920, -180, 1920, 1080)` with `primaryHeight = 900`).
  - Upper secondary monitor (`(0, 900, 1920, 1080)` with `primaryHeight = 900`).
  - Out-of-range & `NaN`/`infinity` normalized inputs clamping safely into `0...1000`.
  - Notch `safeTopInset` clamping for floating HUD/subtitle points.
  - Zero-size display guard (no division by zero / `NaN`).
- [ ] **Step 2:** Run `swift test --filter CoordinateMapperTests` and confirm RED failure.
- [ ] **Step 3 (GREEN):** Implement `Sources/AeroClick/Overlay/CoordinateMapper.swift`.
- [ ] **Step 4:** Run `swift test --filter CoordinateMapperTests` and confirm GREEN with 0 warnings.

---

### Task 3: `AppConfig` & Secret Environment Resolution (TDD)
**Files:**
- Create: `Sources/AeroClick/Core/AppConfig.swift`
- Test: `Tests/AeroClickTests/AppConfigTests.swift`

**Interfaces:**
- Produces:
  - `struct AppConfig: Codable, Sendable, Equatable` (`interactionMode`, `activeProvider`, `providers`, `routing`, `voice`, `tts`)
  - `enum AppConfigError: Error, Equatable, Sendable`
  - `enum AppConfigStore: Sendable`:
    - `static var defaultConfigURL: URL` (`~/.config/aeroclick/config.json`)
    - `static func load(from url: URL) throws -> AppConfig` (returns `.default` when file does not exist; throws `AppConfigError.decodingFailed` on malformed JSON)
    - `static func save(_ config: AppConfig, to url: URL) throws`
    - `static func resolveSecret(_ rawValue: String?, envVar: String?, environment: [String: String]) -> String?`

- [ ] **Step 1 (RED):** Write failing tests in `Tests/AeroClickTests/AppConfigTests.swift` covering:
  - Missing file returns `AppConfig.default` with `configPath` pointing to `~/.config/aeroclick/config.json` and Option A voice defaults.
  - Save + reload round-trip in temp directory.
  - Corrupted JSON throws `AppConfigError.decodingFailed`.
  - Secret resolution via `envVar`, `$ENV_VAR` syntax, unset env var returning `nil` (never returning literal `"$ENV_VAR"`), and empty string returning `nil`.
- [ ] **Step 2:** Run `swift test --filter AppConfigTests` and confirm RED failure.
- [ ] **Step 3 (GREEN):** Implement `Sources/AeroClick/Core/AppConfig.swift`.
- [ ] **Step 4:** Run `swift test --filter AppConfigTests` and confirm GREEN with 0 warnings.

---

### Task 4: Core `AssistantState` Machine (TDD)
**Files:**
- Create: `Sources/AeroClick/Core/AssistantState.swift`
- Test: `Tests/AeroClickTests/AssistantStateTests.swift`

**Interfaces:**
- Produces:
  - `enum AssistantPhase: String, Sendable, Equatable` (`idle`, `listening`, `thinking`, `acting`, `confirming`)
  - `enum ExecutionSafetyMode: String, Codable, Sendable, Equatable` (`guideOnly`, `authorizedExecute`)
  - `enum OverlayInteractionMode: String, Sendable, Equatable` (`passthrough`, `annotation`)
  - `enum AssistantTransitionError: Error, Equatable, Sendable`
  - `struct AssistantStateMachine: Sendable, Equatable` with `mutating func transition(to next: AssistantPhase) throws`, `mutating func resetToIdle()`, `mutating func toggleSafetyMode()`, `mutating func toggleOverlayInteractionMode()`

- [ ] **Step 1 (RED):** Write failing tests in `Tests/AeroClickTests/AssistantStateTests.swift` covering:
  - Happy-path lifecycle: `idle -> listening -> thinking -> acting -> idle` and `thinking -> confirming -> acting -> idle`.
  - Cancel/abort from any active phase back to `idle`.
  - Illegal transitions rejected (e.g., `idle -> acting`, `listening -> acting`, `idle -> confirming`).
  - Safety mode and overlay interaction mode toggles.
- [ ] **Step 2:** Run `swift test --filter AssistantStateTests` and confirm RED failure.
- [ ] **Step 3 (GREEN):** Implement `Sources/AeroClick/Core/AssistantState.swift`.
- [ ] **Step 4:** Run `swift test --filter AssistantStateTests` and confirm GREEN with 0 warnings.

---

### Task 5: Invisible Glass Overlay (`OverlayState`, `OverlayPanelController`, `OverlayCanvasView`)
**Files:**
- Create: `Sources/AeroClick/Overlay/OverlayState.swift`
- Create: `Sources/AeroClick/Overlay/OverlayCanvasView.swift`
- Create: `Sources/AeroClick/Overlay/OverlayPanelController.swift`
- Test: `Tests/AeroClickTests/OverlayStateTests.swift`

**Interfaces:**
- Consumes: `CoordinateMapper`, `DisplayBounds`, `NormalizedPoint`, `NormalizedRect`, `OverlayInteractionMode`
- Produces:
  - `@MainActor @Observable final class OverlayState` (bezier cursor flight, arrival ripple, boxes, arrows, floating notch-safe subtitle, annotation strokes buffer, `clearAll()`, `playDemo(on:)`)
  - `@MainActor final class OverlayPanelController` managing non-activating transparent `NSPanel` (`ignoresMouseEvents` synced to `OverlayInteractionMode`, `.canJoinAllSpaces`, `.fullScreenAuxiliary`, `.stationary`, `windowNumber` accessor for future `SCContentFilter` exclusion).

- [ ] **Step 1 (RED):** Write unit tests in `Tests/AeroClickTests/OverlayStateTests.swift` verifying Bezier interpolation (`quadraticBezier(start:control:end:t:)`), annotation stroke append/clear, and `clearAll()` releasing all transient visual buffers.
- [ ] **Step 2:** Run `swift test --filter OverlayStateTests` and confirm RED failure.
- [ ] **Step 3 (GREEN):** Implement `OverlayState.swift`, `OverlayCanvasView.swift`, and `OverlayPanelController.swift` with strict `@MainActor` isolation and crisp, refined macOS-native visual styling.
- [ ] **Step 4:** Run `swift test` and `swift build` to confirm 0 errors and 0 warnings.

---

### Task 6: Menu Bar App, Permission Checker & `AppDelegate`
**Files:**
- Create: `Sources/AeroClick/App/PermissionManager.swift`
- Create: `Sources/AeroClick/App/MenuBarController.swift`
- Modify: `Sources/AeroClick/App/AeroClickApp.swift`

**Interfaces:**
- Consumes: `AppConfig`, `AppConfigStore`, `AssistantStateMachine`, `OverlayState`, `OverlayPanelController`
- Produces: Menu-bar-only `.accessory` macOS application with read-only permission status display (Accessibility / Screen Recording / Microphone + System Settings shortcuts), `Guide Only` / `Authorized Execute` switch, `Demo Overlay` trigger, `Toggle Annotation Mode`, `Open Config`, and `Quit`.

- [ ] **Step 1:** Implement `PermissionManager.swift`, `MenuBarController.swift`, and wire `AeroClickApp.swift` (`@main` with `NSApplicationDelegate`).
- [ ] **Step 2:** Run `swift build` and `swift test` to confirm 0 warnings and all tests passing.

---

### Task 7: `scripts/run_app.sh` Packaging, `Info.plist` & Ad-Hoc Signing + Final Verification
**Files:**
- Create: `scripts/run_app.sh`

- [ ] **Step 1:** Write `scripts/run_app.sh` supporting `--release`, `--build-only`, assembling `dist/AeroClick.app` with `Info.plist` (`com.local.aeroclick`, `LSUIElement=true`, Microphone / Speech Recognition / Accessibility / Screen Capture descriptions), `codesign --force --deep --sign -`, and `codesign --verify --deep --strict`.
- [ ] **Step 2:** `chmod +x scripts/run_app.sh`, run full verification suite: `swift test`, `swift build`, `./scripts/run_app.sh --build-only`, and `codesign -dvvv dist/AeroClick.app`.
- [ ] **Step 3:** Commit clean Milestone 1 git history and report verified evidence to the user.

---

## Upcoming Milestones (Post-M1 Roadmap)
- **Milestone 2:** `Perception/` (`AXUIElement` tree extraction & compression, `ScreenCaptureKit` ROI capture excluding `OverlayPanelController.windowNumber`, JPEG ≤1024px, dHash dedup) + `Executor/` (`CGEvent` batched macro executor + confirmation HUD).
- **Milestone 3:** `AI/` (`AIProvider`, `OpenAICompatibleProvider`, `GeminiProvider`, `ClaudeProvider`, `CLIBridgeProvider`, `ModelRouter`, static prompt-cache builder + 4–6 turn sliding window).
- **Milestone 4:** `Voice/` (Non-blocking `CGEvent` Push-to-Talk hotkey tap, `AVAudioEngine` + VAD, `WakeWordEngine` protocol, Cloud-first STT + `SFSpeechRecognizer` fallback, `TTSProvider` for Fish Audio / CosyVoice / `AVSpeechSynthesizer` / Edge-TTS) + end-to-end orchestrator.
