import Foundation
import Testing
@testable import AeroClick

@Suite("M3/M4 Silent Direct-Control & RecipeCache Contracts")
struct StreamingProtocolsTests {
    @Test("AudioCaptureConfig uses AVAudioEngine.prepare() and 16kHz mono PCM without always-on pre-roll")
    func audioCaptureConfigDefaults() {
        let config = AudioCaptureConfig.default
        #expect(config.prepareEngineOnLaunch == true)
        #expect(config.sampleRateHz == 16_000)
        #expect(config.channelCount == 1)
        #expect(config.maxDurationSeconds == 30)

        let lowSample = AudioCaptureConfig(sampleRateHz: 1_000)
        #expect(lowSample.sampleRateHz == 8_000)
    }

    @Test("STTResult captures transcript and transport mode cleanly")
    func sttResultProperties() {
        let result = STTResult(text: "打开微信", detectedLanguage: .zh, provider: .cloudOpenAICompatible)
        #expect(result.text == "打开微信")
        #expect(result.detectedLanguage == .zh)
        #expect(result.provider == .cloudOpenAICompatible)
    }

    @Test("ActiveTurnRunner interrupts previous in-flight turn using Swift Task.cancel() without manual generation_id")
    func activeTurnRunnerCancelsPreviousTask() async {
        let runner = ActiveTurnRunner()
        let firstCancelled = CancellationFlag()

        _ = await runner.startNewTurn {
            do {
                try await Task.sleep(nanoseconds: 500_000_000)
            } catch {
                await firstCancelled.markCancelled()
            }
        }

        try? await Task.sleep(nanoseconds: 20_000_000)

        let secondTask = await runner.startNewTurn {
            // Immediate completion of newer turn
        }
        await secondTask.value
        try? await Task.sleep(nanoseconds: 30_000_000)

        #expect(await firstCancelled.wasCancelled == true)
        await runner.cancelActiveTurn()
    }

    @Test("M4 RecipeCache keys by normalized BundleID + intent for 0-token macro replay with OCR verification")
    func recipeCacheMatchesNormalizedBundleAndIntent() {
        var cache = RecipeCache()
        let key = RecipeKey(bundleIdentifier: "com.tencent.xinWeChat", intent: "打开 文件传输助手")
        let recipe = CachedRecipe(
            key: key,
            steps: [
                .action(.shortcut(.find, query: "文件传输助手", submit: true)),
                .verifyOCRContains("文件传输助手"),
            ]
        )
        cache.store(recipe)

        let lookupHit = cache.lookup(bundleIdentifier: "COM.TENCENT.XINWECHAT", intent: "  打开   文件传输助手 ")
        #expect(lookupHit != nil)
        #expect(lookupHit?.steps.count == 2)
        #expect(lookupHit?.hitCount == 0)

        cache.recordHit(bundleIdentifier: "com.tencent.xinWeChat", intent: "打开 文件传输助手")
        #expect(cache.lookup(bundleIdentifier: "com.tencent.xinWeChat", intent: "打开 文件传输助手")?.hitCount == 1)

        #expect(cache.lookup(bundleIdentifier: "com.apple.Safari", intent: "打开 文件传输助手") == nil)
        cache.remove(bundleIdentifier: "com.tencent.xinWeChat", intent: "打开 文件传输助手")
        #expect(cache.lookup(bundleIdentifier: "com.tencent.xinWeChat", intent: "打开 文件传输助手") == nil)
    }
}

private actor CancellationFlag {
    private(set) var wasCancelled = false

    func markCancelled() {
        wasCancelled = true
    }
}
