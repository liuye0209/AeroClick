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

    @Test func cleanPressStartsWithoutHoldTimer() {
        let flags = CGEventFlags.maskAlternate.rawValue | 0x40
        var state = RightOptionStateMachine(mode: .tapToTalk)
        for active in [false, true] {
            let base: UInt64 = active ? 500_000_000 : 100_000_000
            state.setActivity(active ? .listening : .idle)
            let start = state.handleFlagsChanged(keyCode: 61, rawFlags: flags, uptimeNanoseconds: base)
            #expect(start.scheduleHoldTimerToken == nil && start.emittedEvent == (active ? nil : .beginListening))
            #expect(state.handleFlagsChanged(keyCode: 61, rawFlags: 0, uptimeNanoseconds: base + 40_000_000).emittedEvent == (active ? .endListening : nil))
        }
        do {
            state.setActivity(.idle)
            _ = state.handleFlagsChanged(keyCode: 61, rawFlags: flags, uptimeNanoseconds: 1_000_000_000)
            let chord = state.handleKeyDown(keyCode: 8, rawFlags: flags)
            _ = state.handleKeyUp(keyCode: 8)
            #expect(!chord.shouldSwallow && chord.emittedEvent == .cancelHold)
            #expect(state.handleFlagsChanged(keyCode: 61, rawFlags: 0, uptimeNanoseconds: 1_040_000_000).emittedEvent == nil)
        }
        _ = state.handleFlagsChanged(keyCode: 61, rawFlags: flags | CGEventFlags.maskShift.rawValue, uptimeNanoseconds: 1_500_000_000)
        _ = state.handleFlagsChanged(keyCode: 56, rawFlags: flags, uptimeNanoseconds: 1_520_000_000)
        #expect(state.handleFlagsChanged(keyCode: 61, rawFlags: 0, uptimeNanoseconds: 1_540_000_000).emittedEvent == nil)
    }

    @Test func endpointCountsSamplesAcrossOddChunksAndResetsOnSpeech() {
        var detector = SilenceEndpointDetector()
        func feed(_ bytes: Data) -> Bool { detector.consume(bytes) }
        let quiet = Data(repeating: 0, count: 25600)
        let speech = Data(repeating: 0x12, count: 3200)
        #expect(!feed(quiet))
        #expect(!feed(speech))
        #expect(!feed(quiet.prefix(24320)))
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

    @Test func longAndImmediateSecondTap() {
        var state = RightOptionStateMachine(mode: .tapToTalk)
        for t: UInt64 in [1, 900_000_002] {
            _ = state.handleFlagsChanged(keyCode: 61, rawFlags: CGEventFlags.maskAlternate.rawValue | 64, uptimeNanoseconds: t)
            let end = state.handleFlagsChanged(keyCode: 61, rawFlags: 0, uptimeNanoseconds: t == 1 ? 900_000_001 : t + 1)
            #expect(end.emittedEvent == (t == 1 ? nil : .endListening))
            state.setActivity(.listening)
        }
    }
}
