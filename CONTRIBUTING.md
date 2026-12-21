# Contributing to AeroClick

AeroClick is published as an **experimental prototype** with solo maintenance paused. Small bug fixes are welcome, but the project's core problems are architectural rather than cosmetic. Forks, design RFCs, and major structural refactors are explicitly encouraged.

## Priority Areas Seeking Help

If you want to contribute, these three open tracks have the highest impact:

1. **Latency Architecture (Streaming STT + On-Device Routing)**
   - Break up the current serial pipeline (`capture -> local VAD -> cloud STT -> cloud LLM -> AX execution`).
   - Ideas worth exploring: true streaming transcription overlapped with partial intent parsing, an on-device intent router / lightweight local classifier before hitting cloud planners, and predictive perception caching.

2. **Execution Reliability & Fault-Tolerant State Machine**
   - Separate upstream model/network failures (503s, timeouts, quota throttling, WebSocket drops) from local macOS desktop execution state.
   - Replace ad-hoc retry/fallback plumbing with an explicit, recoverable state machine that handles Accessibility tree inconsistencies, mid-action window focus shifts, and TCC/signing disruptions cleanly.

3. **Safe, Low-Power Always-On / Hands-Free Triggering**
   - Move beyond the current manual Right Option `CGEventTap` trigger without violating thermal/power constraints or risking unintended desktop actions.
   - Needs a low-power wake-word or voice-activity front end paired with strict false-wake suppression and fail-closed execution guardrails.

## Before Opening a Pull Request

- **Discuss large changes first**: Open an issue or comment on one of the `help wanted` issues before rewriting core pipelines.
- **Keep PRs focused**: One architectural slice or bug fix per PR.
- **Engineering constraints** (see [AGENTS.md](AGENTS.md) for full details):
  - Pure Swift 6 (`swift-tools-version: 6.0`, macOS 14.2+, Apple Silicon) with strict concurrency (`0` warnings, `0` errors).
  - Zero third-party runtime dependencies by default (if a proposal genuinely requires an external dependency, discuss it in an issue first).
  - Never hardcode API keys, tokens, private paths (e.g. `/Users/<name>/...`), or personal configuration defaults.
  - Any new logic module should include unit tests covering at least one edge case and one failure path.

## Local Verification

Run the test suite and build before submitting:

```bash
swift test
swift build
```

If your changes touch app packaging, entitlements, TCC permissions, or `CGEventTap` behavior, also verify the signed `.app` bundle build:

```bash
./scripts/build_app.sh
```

Include the exact commands you ran and their pass/fail output in your PR description, and clearly note whether a change was verified only via unit tests or also on a live macOS desktop.
