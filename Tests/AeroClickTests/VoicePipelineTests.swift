import Foundation
import Testing
@testable import AeroClick

private actor MockHTTPTransport: HTTPDataTransport {
    var capturedRequests: [URLRequest] = []
    var nextResponse: (Data, Int) = (Data("{\"text\":\"打开微信\"}".utf8), 200)
    var nextError: Error?

    func setResponse(data: Data, statusCode: Int) {
        nextResponse = (data, statusCode)
        nextError = nil
    }

    func setError(_ error: Error) {
        nextError = error
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        capturedRequests.append(request)
        if let nextError {
            throw nextError
        }
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://example.com")!,
            statusCode: nextResponse.1,
            httpVersion: nil,
            headerFields: nil
        )!
        return (nextResponse.0, response)
    }
}

private actor SequenceMockHTTPTransport: HTTPDataTransport {
    enum Step: Sendable {
        case response(Data, Int)
        case error(Error)
    }

    var capturedRequests: [URLRequest] = []
    private var steps: [Step]

    init(steps: [Step]) {
        self.steps = steps
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        capturedRequests.append(request)
        let current = steps.isEmpty ? .response(Data("{\"text\":\"ok\"}".utf8), 200) : steps.removeFirst()
        switch current {
        case let .error(error):
            throw error
        case let .response(data, statusCode):
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://example.com")!,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: nil
            )!
            return (data, response)
        }
    }
}

private actor MockFallbackSTT: STTProvider {
    var callCount = 0
    var resultText: String

    init(resultText: String = "打开微信") {
        self.resultText = resultText
    }

    func transcribe(wavData: Data) async throws -> STTResult {
        callCount += 1
        return STTResult(text: resultText, detectedLanguage: .zh, provider: .appleSpeechFallback)
    }
}

@Suite("Voice: WAVEncoder & STTProvider")
struct VoicePipelineTests {
    @Test("WAVEncoder generates valid 44-byte 16kHz mono PCM16 RIFF/WAVE header")
    func encodesValidMono16kWAV() {
        let pcm = Data(repeating: 0x01, count: 640) // 20ms at 16kHz 16-bit mono
        let wav = WAVEncoder.encodePCM16Mono(pcmData: pcm, sampleRate: 16_000)

        #expect(wav.count == 44 + 640)
        #expect(String(data: wav.subdata(in: 0..<4), encoding: .ascii) == "RIFF")
        #expect(String(data: wav.subdata(in: 8..<12), encoding: .ascii) == "WAVE")
        #expect(String(data: wav.subdata(in: 12..<16), encoding: .ascii) == "fmt ")
        #expect(String(data: wav.subdata(in: 36..<40), encoding: .ascii) == "data")

        let channels = wav.subdata(in: 22..<24).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
        let sampleRate = wav.subdata(in: 24..<28).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        let bitsPerSample = wav.subdata(in: 34..<36).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
        let dataSize = wav.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }

        #expect(channels == 1)
        #expect(sampleRate == 16_000)
        #expect(bitsPerSample == 16)
        #expect(dataSize == 640)
    }

    @Test("CloudWhisperSTTProvider sends OpenAI-compatible multipart form data and parses transcript")
    func cloudWhisperTranscribesMultipartWAV() async throws {
        let transport = MockHTTPTransport()
        let provider = CloudWhisperSTTProvider(
            endpointURL: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!,
            model: "whisper-large-v3-turbo",
            apiKey: "gsk-test-key",
            transport: transport
        )

        let wav = WAVEncoder.encodePCM16Mono(pcmData: Data(repeating: 0x02, count: 320), sampleRate: 16_000)
        let result = try await provider.transcribe(wavData: wav)

        #expect(result.text == "打开微信")
        #expect(result.provider == .cloudOpenAICompatible)

        let requests = await transport.capturedRequests
        #expect(requests.count == 1)
        #expect(requests[0].httpMethod == "POST")
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer gsk-test-key")
        let contentType = requests[0].value(forHTTPHeaderField: "Content-Type") ?? ""
        #expect(contentType.hasPrefix("multipart/form-data; boundary="))
        let bodyString = String(decoding: requests[0].httpBody ?? Data(), as: UTF8.self)
        #expect(bodyString.contains("name=\"model\""))
        #expect(bodyString.contains("whisper-large-v3-turbo"))
        #expect(bodyString.contains("filename=\"audio.wav\""))
    }

    @Test("CloudWhisperSTTProvider rejects empty audio and surfaces HTTP failures")
    func cloudWhisperHandlesEmptyAndHTTPErrors() async {
        let transport = MockHTTPTransport()
        let provider = CloudWhisperSTTProvider(
            endpointURL: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!,
            model: "whisper-large-v3-turbo",
            apiKey: "gsk-test-key",
            transport: transport
        )

        await #expect(throws: STTError.emptyAudio) {
            _ = try await provider.transcribe(wavData: Data())
        }

        await transport.setResponse(data: Data("{\"error\":\"rate_limit\"}".utf8), statusCode: 429)
        let wav = WAVEncoder.encodePCM16Mono(pcmData: Data(repeating: 0x02, count: 320), sampleRate: 16_000)
        await #expect(throws: STTError.self) {
            _ = try await provider.transcribe(wavData: wav)
        }
    }

    @Test("HybridSTTProvider uses cloud strictly under cloudFirst and only invokes Apple Speech under appleNative")
    func hybridSTTStrategyIsolation() async throws {
        let wav = WAVEncoder.encodePCM16Mono(pcmData: Data(repeating: 0x03, count: 320), sampleRate: 16_000)

        // Default .cloudFirst with missing API key -> fails explicitly without touching Apple Speech
        let noKeyTransport = MockHTTPTransport()
        let fallback = MockFallbackSTT(resultText: "打开Safari")
        let noKeyHybrid = HybridSTTProvider(
            config: AppConfig.default.voice,
            environment: [:],
            transport: noKeyTransport,
            fallbackProvider: fallback
        )
        await #expect(throws: STTError.missingAPIKey(envVar: "GEMINI_API_KEY")) {
            _ = try await noKeyHybrid.transcribe(wavData: wav)
        }
        #expect(await noKeyTransport.capturedRequests.isEmpty)
        #expect(await fallback.callCount == 0)

        // Explicit .appleNative -> uses Apple Speech provider
        var nativeConfig = AppConfig.default.voice
        nativeConfig.sttStrategy = .appleNative
        let nativeHybrid = HybridSTTProvider(
            config: nativeConfig,
            environment: [:],
            transport: noKeyTransport,
            fallbackProvider: fallback
        )
        let nativeResult = try await nativeHybrid.transcribe(wavData: wav)
        #expect(nativeResult.text == "打开Safari")
        #expect(nativeResult.provider == .appleSpeechFallback)
        #expect(await fallback.callCount == 1)

        // With API key -> cloud first (Gemini native)
        let cloudTransport = MockHTTPTransport()
        await cloudTransport.setResponse(
            data: Data(#"{"candidates":[{"content":{"parts":[{"text":"打开微信"}]}}]}"#.utf8),
            statusCode: 200
        )
        let fallback2 = MockFallbackSTT(resultText: "unused")
        let cloudHybrid = HybridSTTProvider(
            config: AppConfig.default.voice,
            environment: ["GEMINI_API_KEY": "gm-live"],
            transport: cloudTransport,
            fallbackProvider: fallback2
        )
        let cloudResult = try await cloudHybrid.transcribe(wavData: wav)
        #expect(cloudResult.text == "打开微信")
        #expect(cloudResult.provider == .cloudGemini)
        #expect(await fallback2.callCount == 0)
    }

    @Test("AudioRecorder emits start/stop sound cue hooks via injectable RecordingCuePlayer")
    func audioRecorderCueHooks() {
        final class SpyCuePlayer: RecordingCuePlayer, @unchecked Sendable {
            var startCount = 0
            var stopCount = 0
            func playStartCue() { startCount += 1 }
            func playStopCue() { stopCount += 1 }
        }

        let spy = SpyCuePlayer()
        let recorder = AudioRecorder(config: .default, cuePlayer: spy)
        // Stop when not recording should not emit a spurious stop cue
        _ = recorder.stopRecording()
        #expect(spy.startCount == 0)
        #expect(spy.stopCount == 0)

        // Default SystemSoundCuePlayer exposes non-empty macOS system sound names
        let systemCue = SystemSoundCuePlayer()
        #expect(!systemCue.startSoundName.isEmpty)
        #expect(!systemCue.stopSoundName.isEmpty)
    }

    @Test("AudioSampleAnalyzer computes WAV duration from RIFF header and handles empty/short buffers")
    func wavDurationCalculationHandlesValidAndEmptyWAV() {
        let halfSec16k = WAVEncoder.encodePCM16Mono(pcmData: Data(repeating: 0x04, count: 16_000), sampleRate: 16_000)
        #expect(abs(AudioSampleAnalyzer.wavDurationSeconds(halfSec16k) - 0.5) < 0.001)

        let quarterSec48k = WAVEncoder.encodePCM16Mono(pcmData: Data(repeating: 0x04, count: 24_000), sampleRate: 48_000)
        #expect(abs(AudioSampleAnalyzer.wavDurationSeconds(quarterSec48k) - 0.25) < 0.001)

        #expect(AudioSampleAnalyzer.wavDurationSeconds(Data()) == 0)
        #expect(AudioSampleAnalyzer.wavDurationSeconds(Data(repeating: 0, count: 44)) == 0)
    }

    @Test("CloudWhisperSTTProvider trims API key, maps URLError timeout/network failures, and redacts HTTP error bodies")
    func cloudWhisperTrimsAPIKeyMapsNetworkErrorsAndRedactsHTTPErrors() async throws {
        let wav = WAVEncoder.encodePCM16Mono(pcmData: Data(repeating: 0x04, count: 640), sampleRate: 16_000)

        // Whitespace around key & model is trimmed before sending
        let trimTransport = MockHTTPTransport()
        let trimProvider = CloudWhisperSTTProvider(
            endpointURL: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!,
            model: "  whisper-large-v3-turbo\n",
            apiKey: "  gsk-trimmed-key\n",
            transport: trimTransport
        )
        _ = try await trimProvider.transcribe(wavData: wav)
        let sentRequests = await trimTransport.capturedRequests
        #expect(sentRequests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer gsk-trimmed-key")

        // Whitespace-only API key fails before hitting transport
        let emptyKeyTransport = MockHTTPTransport()
        let emptyKeyProvider = CloudWhisperSTTProvider(
            endpointURL: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!,
            model: "whisper-large-v3-turbo",
            apiKey: "   \n ",
            transport: emptyKeyTransport
        )
        await #expect(throws: STTError.missingAPIKey(envVar: "GROQ_API_KEY")) {
            _ = try await emptyKeyProvider.transcribe(wavData: wav)
        }
        #expect(await emptyKeyTransport.capturedRequests.isEmpty)

        // URLError.timedOut -> STTError.networkTimeout
        let timeoutTransport = MockHTTPTransport()
        await timeoutTransport.setError(URLError(.timedOut))
        let timeoutProvider = CloudWhisperSTTProvider(
            endpointURL: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!,
            model: "whisper-large-v3-turbo",
            apiKey: "gsk-live",
            transport: timeoutTransport
        )
        await #expect(throws: STTError.networkTimeout) {
            _ = try await timeoutProvider.transcribe(wavData: wav)
        }

        // Non-timeout URLError -> STTError.networkError
        let offlineTransport = MockHTTPTransport()
        await offlineTransport.setError(URLError(.notConnectedToInternet))
        let offlineProvider = CloudWhisperSTTProvider(
            endpointURL: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!,
            model: "whisper-large-v3-turbo",
            apiKey: "gsk-live",
            transport: offlineTransport
        )
        do {
            _ = try await offlineProvider.transcribe(wavData: wav)
            Issue.record("Expected STTError.networkError")
        } catch let STTError.networkError(code, _) {
            #expect(code == URLError.notConnectedToInternet.rawValue)
        }

        // HTTP error body redacts any echoed secret tokens
        let redactTransport = MockHTTPTransport()
        await redactTransport.setResponse(
            data: Data("{\"error\":\"Invalid key gsk_secret_token_123456789\"}".utf8),
            statusCode: 401
        )
        let redactProvider = CloudWhisperSTTProvider(
            endpointURL: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!,
            model: "whisper-large-v3-turbo",
            apiKey: "gsk-live",
            transport: redactTransport
        )
        do {
            _ = try await redactProvider.transcribe(wavData: wav)
            Issue.record("Expected STTError.httpError")
        } catch let STTError.httpError(statusCode, message) {
            #expect(statusCode == 401)
            #expect(!message.contains("gsk_secret_token_123456789"))
            #expect(message.contains("[REDACTED]"))
        }
    }

    @Test("HybridSTTProvider validates endpoint scheme/host and STTError formats specific HUD messages")
    func hybridSTTValidatesEndpointAndFormatsSpecificHUDMessages() async {
        let wav = WAVEncoder.encodePCM16Mono(pcmData: Data(repeating: 0x04, count: 640), sampleRate: 16_000)
        var badConfig = AppConfig.default.voice
        badConfig.sttEndpointURL = "not-a-valid-endpoint"
        let hybrid = HybridSTTProvider(
            config: badConfig,
            environment: ["GEMINI_API_KEY": "gm-live"]
        )
        await #expect(throws: STTError.invalidEndpoint("not-a-valid-endpoint")) {
            _ = try await hybrid.transcribe(wavData: wav)
        }

        #expect(STTError.hudMessage(for: STTError.missingAPIKey(envVar: "GROQ_API_KEY")).contains("GROQ_API_KEY"))
        #expect(STTError.hudMessage(for: STTError.networkTimeout).contains("超时"))
        #expect(STTError.hudMessage(for: STTError.httpError(statusCode: 401, message: "unauthorized")).contains("401"))
        #expect(STTError.hudMessage(for: STTError.httpError(statusCode: 429, message: "rate limit")).contains("429"))
        #expect(STTError.hudMessage(for: STTError.httpError(statusCode: 503, message: "unavailable")).contains("503"))
        #expect(STTError.hudMessage(for: STTError.appleSpeechUnauthorized(status: "denied")).contains("未授权"))
        #expect(STTError.hudMessage(for: STTError.emptyAudio).contains("未录到"))
        #expect(STTError.hudMessage(for: STTError.emptyTranscript).contains("未识别到") || STTError.hudMessage(for: STTError.emptyTranscript).contains("有效"))
    }

    @Test("CloudWhisperSTTProvider writes language multipart field by default and omits it for auto/empty")
    func cloudWhisperLanguageMultipartFieldHandling() async throws {
        let wav = WAVEncoder.encodePCM16Mono(pcmData: Data(repeating: 0x05, count: 640), sampleRate: 16_000)

        // Default "zh" writes language=zh
        let zhTransport = MockHTTPTransport()
        let zhProvider = CloudWhisperSTTProvider(
            endpointURL: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!,
            model: "whisper-large-v3-turbo",
            apiKey: "gsk-test",
            language: "zh",
            retryDelayNanoseconds: 0,
            transport: zhTransport
        )
        _ = try await zhProvider.transcribe(wavData: wav)
        let zhBody = String(decoding: (await zhTransport.capturedRequests.first)?.httpBody ?? Data(), as: UTF8.self)
        #expect(zhBody.contains("name=\"language\"\r\n\r\nzh\r\n"))

        // "auto" omits languageCodes field in Gemini default cloud STT
        let autoTransport = MockHTTPTransport()
        await autoTransport.setResponse(
            data: Data(#"{"candidates":[{"content":{"parts":[{"text":"打开微信"}]}}]}"#.utf8),
            statusCode: 200
        )
        var autoConfig = AppConfig.default.voice
        autoConfig.sttLanguage = "auto"
        let autoHybrid = HybridSTTProvider(
            config: autoConfig,
            environment: ["GEMINI_API_KEY": "gm-live"],
            transport: autoTransport
        )
        _ = try await autoHybrid.transcribe(wavData: wav)
        let autoBody = String(decoding: (await autoTransport.capturedRequests.first)?.httpBody ?? Data(), as: UTF8.self)
        #expect(!autoBody.contains("languageCodes"))

        // Empty language also omits field
        let emptyTransport = MockHTTPTransport()
        let emptyLangProvider = CloudWhisperSTTProvider(
            endpointURL: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!,
            model: "whisper-large-v3-turbo",
            apiKey: "gsk-test",
            language: "  ",
            retryDelayNanoseconds: 0,
            transport: emptyTransport
        )
        _ = try await emptyLangProvider.transcribe(wavData: wav)
        let emptyBody = String(decoding: (await emptyTransport.capturedRequests.first)?.httpBody ?? Data(), as: UTF8.self)
        #expect(!emptyBody.contains("name=\"language\""))
    }

    @Test("STTTranscriptCleaner strips noise tags and CloudWhisperSTTProvider throws emptyTranscript when no valid content remains")
    func transcriptNoiseCleaningAndEmptyTranscriptError() async throws {
        #expect(STTTranscriptCleaner.cleanAndValidate("[BLANK_AUDIO] 打开微信 (coughing) ♪") == "打开微信")
        #expect(STTTranscriptCleaner.cleanAndValidate("  (laughter) Open Chrome 2 ♫  ") == "Open Chrome 2")
        #expect(STTTranscriptCleaner.cleanAndValidate("（音乐）  搜索 123  [Silence]") == "搜索 123")
        #expect(STTTranscriptCleaner.cleanAndValidate("[BLANK_AUDIO]") == nil)
        #expect(STTTranscriptCleaner.cleanAndValidate("(coughing) ♪ ♫ ...") == nil)
        #expect(STTTranscriptCleaner.cleanAndValidate("   。，！？   ") == nil)

        let wav = WAVEncoder.encodePCM16Mono(pcmData: Data(repeating: 0x05, count: 640), sampleRate: 16_000)

        // Pure noise response throws STTError.emptyTranscript with 0 retries
        let noiseTransport = SequenceMockHTTPTransport(steps: [
            .response(Data("{\"text\":\"[BLANK_AUDIO] (coughing) ♪\"}".utf8), 200),
        ])
        let noiseProvider = CloudWhisperSTTProvider(
            endpointURL: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!,
            model: "whisper-large-v3-turbo",
            apiKey: "gsk-test",
            retryDelayNanoseconds: 0,
            transport: noiseTransport
        )
        await #expect(throws: STTError.emptyTranscript) {
            _ = try await noiseProvider.transcribe(wavData: wav)
        }
        #expect(await noiseTransport.capturedRequests.count == 1)

        // Mixed noise + valid speech returns cleaned transcript
        let mixedTransport = SequenceMockHTTPTransport(steps: [
            .response(Data("{\"text\":\"[Music] 打开Safari ♪\"}".utf8), 200),
        ])
        let mixedProvider = CloudWhisperSTTProvider(
            endpointURL: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!,
            model: "whisper-large-v3-turbo",
            apiKey: "gsk-test",
            retryDelayNanoseconds: 0,
            transport: mixedTransport
        )
        let cleaned = try await mixedProvider.transcribe(wavData: wav)
        #expect(cleaned.text == "打开Safari")
    }

    @Test("CloudWhisperSTTProvider retries once on network/429/5xx and never retries on 400/401/403")
    func cloudWhisperRetryPolicy() async throws {
        let wav = WAVEncoder.encodePCM16Mono(pcmData: Data(repeating: 0x05, count: 640), sampleRate: 16_000)
        let endpoint = URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!

        // 429 then 200 -> succeeds on 2nd attempt
        let rateLimitRecoverTransport = SequenceMockHTTPTransport(steps: [
            .response(Data("{\"error\":\"rate_limit\"}".utf8), 429),
            .response(Data("{\"text\":\"打开微信\"}".utf8), 200),
        ])
        let rateLimitProvider = CloudWhisperSTTProvider(
            endpointURL: endpoint,
            model: "whisper-large-v3-turbo",
            apiKey: "gsk-test",
            retryDelayNanoseconds: 1_000_000,
            transport: rateLimitRecoverTransport
        )
        let recovered429 = try await rateLimitProvider.transcribe(wavData: wav)
        #expect(recovered429.text == "打开微信")
        #expect(await rateLimitRecoverTransport.capturedRequests.count == 2)

        // 503 then 503 -> stops after 1 retry (2 total requests)
        let serverFailTransport = SequenceMockHTTPTransport(steps: [
            .response(Data("{\"error\":\"unavailable\"}".utf8), 503),
            .response(Data("{\"error\":\"unavailable\"}".utf8), 503),
        ])
        let serverFailProvider = CloudWhisperSTTProvider(
            endpointURL: endpoint,
            model: "whisper-large-v3-turbo",
            apiKey: "gsk-test",
            retryDelayNanoseconds: 1_000_000,
            transport: serverFailTransport
        )
        do {
            _ = try await serverFailProvider.transcribe(wavData: wav)
            Issue.record("Expected HTTP 503 error")
        } catch let STTError.httpError(statusCode, _) {
            #expect(statusCode == 503)
        }
        #expect(await serverFailTransport.capturedRequests.count == 2)

        // Network error then 200 -> recovers on 2nd attempt
        let netRecoverTransport = SequenceMockHTTPTransport(steps: [
            .error(URLError(.timedOut)),
            .response(Data("{\"text\":\"打开终端\"}".utf8), 200),
        ])
        let netRecoverProvider = CloudWhisperSTTProvider(
            endpointURL: endpoint,
            model: "whisper-large-v3-turbo",
            apiKey: "gsk-test",
            retryDelayNanoseconds: 1_000_000,
            transport: netRecoverTransport
        )
        let recoveredNet = try await netRecoverProvider.transcribe(wavData: wav)
        #expect(recoveredNet.text == "打开终端")
        #expect(await netRecoverTransport.capturedRequests.count == 2)

        // 400, 401, 403 -> never retried (1 attempt each)
        for status in [400, 401, 403] {
            let noRetryTransport = SequenceMockHTTPTransport(steps: [
                .response(Data("{\"error\":\"client_err\"}".utf8), status),
                .response(Data("{\"text\":\"should-not-reach\"}".utf8), 200),
            ])
            let noRetryProvider = CloudWhisperSTTProvider(
                endpointURL: endpoint,
                model: "whisper-large-v3-turbo",
                apiKey: "gsk-test",
                retryDelayNanoseconds: 1_000_000,
                transport: noRetryTransport
            )
            do {
                _ = try await noRetryProvider.transcribe(wavData: wav)
                Issue.record("Expected HTTP \(status) error")
            } catch let STTError.httpError(statusCode, _) {
                #expect(statusCode == status)
            }
            #expect(await noRetryTransport.capturedRequests.count == 1)
        }
    }
}
