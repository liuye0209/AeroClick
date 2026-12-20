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
            state.setActivity(active ? .listening : .idle)
            let start = state.handleFlagsChanged(keyCode: 61, rawFlags: flags)
            #expect(start.scheduleHoldTimerToken == nil && start.emittedEvent == nil)
            #expect(state.handleFlagsChanged(keyCode: 61, rawFlags: 0).emittedEvent == (active ? .endListening : .beginListening))
        }
        for key in [true, false] {
            _ = state.handleFlagsChanged(keyCode: 61, rawFlags: flags)
            let chord = key ? state.handleKeyDown(keyCode: 8, rawFlags: flags) : state.handleMouseDown()
            #expect(!chord.shouldSwallow && chord.emittedEvent == nil)
            #expect(state.handleFlagsChanged(keyCode: 61, rawFlags: 0).emittedEvent == nil)
        }
        _ = state.handleFlagsChanged(keyCode: 61, rawFlags: flags | CGEventFlags.maskShift.rawValue)
        _ = state.handleFlagsChanged(keyCode: 56, rawFlags: flags)
        #expect(state.handleFlagsChanged(keyCode: 61, rawFlags: 0).emittedEvent == nil)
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
}
