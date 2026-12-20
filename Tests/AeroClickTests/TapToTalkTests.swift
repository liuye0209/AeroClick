import CoreGraphics
import Foundation
import Testing
@testable import AeroClick

struct TapToTalkTests {
    @Test func legacyVoiceDefaultsToTapAndHoldRoundTrips() throws {
        var data = try JSONEncoder().encode(AppConfig.default.voice)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "triggerMode")
        data = try JSONSerialization.data(withJSONObject: json)
        var voice = try JSONDecoder().decode(VoiceConfig.self, from: data)
        #expect(voice.triggerMode == .tapToTalk)
        voice.triggerMode = .pushToTalk
        #expect(try JSONDecoder().decode(VoiceConfig.self, from: JSONEncoder().encode(voice)).triggerMode == .pushToTalk)
    }

    @Test func cleanReleaseTogglesWithoutHoldTimer() {
        let flags = CGEventFlags.maskAlternate.rawValue | 0x40
        var state = RightOptionStateMachine(mode: .tapToTalk)
        for active in [false, true] {
            let base: UInt64 = active ? 500_000_000 : 100_000_000
            state.setActivity(active ? .listening : .idle)
            let start = state.handleFlagsChanged(keyCode: 61, rawFlags: flags, uptimeNanoseconds: base)
            #expect(start.scheduleHoldTimerToken == nil && start.emittedEvent == nil)
            #expect(state.handleFlagsChanged(keyCode: 61, rawFlags: 0, uptimeNanoseconds: base + 40_000_000).emittedEvent == (active ? .endListening : .beginListening))
        }
        for key in [true, false] {
            _ = state.handleFlagsChanged(keyCode: 61, rawFlags: flags, uptimeNanoseconds: 1_000_000_000)
            let chord = key ? state.handleKeyDown(keyCode: 8, rawFlags: flags) : state.handleMouseDown()
            #expect(!chord.shouldSwallow && chord.emittedEvent == nil)
            #expect(state.handleFlagsChanged(keyCode: 61, rawFlags: 0, uptimeNanoseconds: 1_040_000_000).emittedEvent == nil)
        }
        _ = state.handleFlagsChanged(keyCode: 61, rawFlags: flags | CGEventFlags.maskShift.rawValue, uptimeNanoseconds: 1_500_000_000)
        _ = state.handleFlagsChanged(keyCode: 56, rawFlags: flags, uptimeNanoseconds: 1_520_000_000)
        #expect(state.handleFlagsChanged(keyCode: 61, rawFlags: 0, uptimeNanoseconds: 1_540_000_000).emittedEvent == nil)
    }

    @Test func endpointCountsSamplesAcrossOddChunksAndResetsOnSpeech() {
        var detector = SilenceEndpointDetector()
        func feed(_ bytes: Data) -> Bool { detector.consume(bytes) }
        let quiet = Data(repeating: 0, count: 38400)
        let speech = Data(repeating: 0x12, count: 3200)
        #expect(!feed(quiet))
        #expect(!feed(speech))
        #expect(!feed(quiet.prefix(32000)))
        #expect(!feed(speech))
        #expect(!feed(quiet.dropLast()))
        #expect(feed(Data([0])))
        #expect(!feed(quiet))
    }

    @Test func adaptiveNoiseAndImpulseDoNotStartSpeech() {
        var detector = SilenceEndpointDetector()
        func feed(_ bytes: Data) -> Bool { detector.consume(bytes) }
        let noise = Data(repeating: 1, count: 64000)
        #expect(!feed(noise))
        #expect(!feed(Data(repeating: 30, count: 640)))
        #expect(!feed(noise))
        #expect(!feed(Data(repeating: 20, count: 6400)))
        #expect(feed(noise))
    }
}

extension TapToTalkTests {
    @Test func modifierPressedAfterKeyDoesNotStartCapture() {
        var state = RightOptionStateMachine(mode: .tapToTalk)
        _ = state.handleKeyDown(keyCode: 8, rawFlags: 0)
        _ = state.handleFlagsChanged(keyCode: 61, rawFlags: CGEventFlags.maskAlternate.rawValue | 0x40)
        _ = state.handleKeyUp(keyCode: 8)
        let release = state.handleFlagsChanged(keyCode: 61, rawFlags: 0)
        #expect(release.emittedEvent == nil)
    }

    @Test func rightOptionIgnoredWhileBusyOrConfirming() {
        let flags = CGEventFlags.maskAlternate.rawValue | RightOptionStateMachine.rightOptionDeviceFlag
        var state = RightOptionStateMachine(mode: .tapToTalk)
        var t: UInt64 = 1_000_000_000
        for activity in [TriggerPipelineActivity.busy, .confirming] {
            state.setActivity(activity)
            let down = state.handleFlagsChanged(keyCode: 61, rawFlags: flags, uptimeNanoseconds: t)
            t += 30_000_000
            let up = state.handleFlagsChanged(keyCode: 61, rawFlags: 0, uptimeNanoseconds: t)
            t += 400_000_000
            #expect(down.emittedEvent == nil && !down.shouldSwallow)
            #expect(up.emittedEvent == nil && !up.shouldSwallow)
            #expect(!state.isHoldingTrigger)
        }
        // Even if activity becomes busy mid-press before release, release is still ignored.
        state.setActivity(.idle)
        _ = state.handleFlagsChanged(keyCode: 61, rawFlags: flags, uptimeNanoseconds: t)
        state.setActivity(.busy)
        let midBusyRelease = state.handleFlagsChanged(keyCode: 61, rawFlags: 0, uptimeNanoseconds: t + 30_000_000)
        #expect(midBusyRelease.emittedEvent == nil)
        // Escape still works as the sole emergency stop.
        state.setActivity(.busy)
        let esc = state.handleKeyDown(keyCode: RightOptionStateMachine.escapeKeyCode, rawFlags: 0)
        #expect(esc.shouldSwallow && esc.emittedEvent == .escapePressed)
        // Confirming Return still works cleanly after an ignored Right Option tap.
        state.setActivity(.confirming)
        let ret = state.handleKeyDown(keyCode: RightOptionStateMachine.returnKeyCode, rawFlags: 0)
        #expect(ret.shouldSwallow && ret.emittedEvent == .returnPressed)
    }

    @Test func rapidRightOptionTapsAreDebounced() {
        let flags = CGEventFlags.maskAlternate.rawValue | RightOptionStateMachine.rightOptionDeviceFlag
        var state = RightOptionStateMachine(mode: .tapToTalk)
        state.setActivity(.idle)

        // First tap at 1_000ms starts listening.
        _ = state.handleFlagsChanged(keyCode: 61, rawFlags: flags, uptimeNanoseconds: 1_000_000_000)
        let first = state.handleFlagsChanged(keyCode: 61, rawFlags: 0, uptimeNanoseconds: 1_020_000_000)
        #expect(first.emittedEvent == .beginListening)

        // Rapid second tap 80ms later (before or after activity flips to .listening) is debounced.
        _ = state.handleFlagsChanged(keyCode: 61, rawFlags: flags, uptimeNanoseconds: 1_080_000_000)
        let second = state.handleFlagsChanged(keyCode: 61, rawFlags: 0, uptimeNanoseconds: 1_100_000_000)
        #expect(second.emittedEvent == nil)

        state.setActivity(.listening)
        // Third tap at +249ms from first emit is still within 250ms debounce window.
        _ = state.handleFlagsChanged(keyCode: 61, rawFlags: flags, uptimeNanoseconds: 1_240_000_000)
        let third = state.handleFlagsChanged(keyCode: 61, rawFlags: 0, uptimeNanoseconds: 1_269_999_999)
        #expect(third.emittedEvent == nil)

        // Tap at +250ms from first emit succeeds and emits .endListening exactly once.
        _ = state.handleFlagsChanged(keyCode: 61, rawFlags: flags, uptimeNanoseconds: 1_270_000_000)
        let fourth = state.handleFlagsChanged(keyCode: 61, rawFlags: 0, uptimeNanoseconds: 1_270_000_000)
        #expect(fourth.emittedEvent == .endListening)

        // Immediate bounce right after stop is also debounced even if pipeline returned to .idle.
        state.setActivity(.idle)
        _ = state.handleFlagsChanged(keyCode: 61, rawFlags: flags, uptimeNanoseconds: 1_350_000_000)
        let bounce = state.handleFlagsChanged(keyCode: 61, rawFlags: 0, uptimeNanoseconds: 1_380_000_000)
        #expect(bounce.emittedEvent == nil)
    }
}
