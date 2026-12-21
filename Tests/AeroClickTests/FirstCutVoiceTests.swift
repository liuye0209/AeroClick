import Foundation
import Testing
@testable import AeroClick

struct FirstCutVoiceTests {
    let speech = Data(repeating: 20, count: 640 * 15)
    let pause = Data(repeating: 0, count: 640 * 20)

    @Test func endpointAndNoiseEscape() {
        var vad = SilenceEndpointDetector()
        let beforeEndpoint = vad.consume(speech + pause + pause.dropLast())
        #expect(!beforeEndpoint)
        let ended2 = vad.consume(Data([0]))
        #expect(ended2)
        var noisy = SilenceEndpointDetector()
        let ended3 = noisy.consume(speech + Data(repeating: 5, count: 640 * 100))
        #expect(ended3)
        var fan = SilenceEndpointDetector()
        let escaped = fan.consume(speech + Data(repeating: 18, count: 640 * 105))
        #expect(escaped)
        var longer = SilenceEndpointDetector(silenceMs: 1000)
        let ended4 = longer.consume(speech + pause + pause)
        #expect(!ended4)
        let ended5 = longer.consume(pause)
        #expect(ended5)
    }

    @Test func debounceNearEndpoint() {
        let frame = speech.prefix(640)
        let quiet = Data(repeating: 0, count: 640 * 39)
        var vad = SilenceEndpointDetector()
        let ended0 = !vad.consume(speech + quiet + frame)
        #expect(ended0)
        let ended1 = vad.consume(Data(repeating: 0, count: 640))
        #expect(ended1)
        var resumed = SilenceEndpointDetector()
        let ended2 = !resumed.consume(speech + quiet + frame + frame + quiet)
        #expect(ended2)
        let ended3 = resumed.consume(Data(repeating: 0, count: 640))
        #expect(ended3)
    }

    @Test func usageAndHeadroom() {
        let trace = TurnLatency()
        trace.recordUsage(Data("{}".utf8))
        #expect(trace.summary.contains("thoughtTokens=na"))
        trace.recordUsage(Data(#"{"usageMetadata":{"promptTokenCount":12,"candidatesTokenCount":5,"thoughtsTokenCount":9}}"#.utf8))
        #expect(trace.summary.contains("thoughtTokens=9"))
        #expect(trace.summary.contains("promptTokens=12"))
        #expect(trace.summary.contains("outputTokens=5"))
        #expect(GeminiProvider.buildGenerationConfig(forModel: "gemini-helium")["maxOutputTokens"] as? Int == 4096)
    }
}
