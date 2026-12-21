import CoreGraphics
import Foundation
import Testing
import os
@testable import AeroClick

private actor ScriptedHTTPTransport: HTTPDataTransport {
    enum Step: Sendable {
        case response(statusCode: Int, body: String)
        case error(any Error)
    }

    private var steps: [Step]
    private(set) var capturedRequests: [URLRequest] = []

    let advance: @Sendable (Int) -> Void
    init(steps: [Step], advance: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.advance = advance
        self.steps = steps
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        capturedRequests.append(request)
        advance(capturedRequests.count)
        let step = steps.isEmpty ? .response(statusCode: 200, body: "{}") : steps.removeFirst()
        switch step {
        case let .error(error):
            throw error
        case let .response(statusCode, body):
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://generativelanguage.googleapis.com")!,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: nil
            )!
            return (Data(body.utf8), response)
        }
    }
}

@Suite("Unified Gemini STT & Architecture")
struct GeminiUnifiedArchitectureTests {
    private let sampleWAV = WAVEncoder.encodePCM16Mono(
        pcmData: Data(repeating: 0x06, count: 640),
        sampleRate: 16_000
    )

    private let samplePerception = CompiledPerception(
        appName: "Safari",
        bundleIdentifier: "com.apple.Safari",
        windowTitle: "Start Page",
        windowAXFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
        elementMap: .empty,
        manifest: "[1] btn \"搜索\"",
        estimatedTokens: 10,
        axNodeCount: 1,
        ocrLineCount: 0,
        fusedElementCount: 1,
        ocrElapsedMilliseconds: 5,
        axTimedOutOrUnavailable: false
    )

    @Test("AppConfig.default unifies planning, vision, and cloud STT on Gemini with single GEMINI_API_KEY")
    func defaultConfigIsUnifiedGemini() {
        let config = AppConfig.default
        #expect(config.activeProvider == .gemini)
        #expect(config.routing.visionProvider == .gemini)
        #expect(config.providers.gemini.baseURL == "https://generativelanguage.googleapis.com/v1beta")
        #expect(config.providers.gemini.model == "gemini-helium")
        #expect(config.providers.gemini.apiKeyEnv == "GEMINI_API_KEY")

        #expect(config.voice.sttStrategy == .cloudFirst)
        #expect(config.voice.sttEndpointURL == "https://generativelanguage.googleapis.com/v1beta")
        #expect(config.voice.sttModel == "gemini-transcribe-1")
        #expect(config.voice.sttLanguage == "zh")
        #expect(config.voice.sttAPIKeyEnv == "GEMINI_API_KEY")
        #expect(config.voice.sttAPIKey == nil)
    }

    @Test("GeminiTranscribeSTTProvider builds generateContent JSON with x-goog-api-key header, inlineData, and SMART languageCodes")
    func geminiSTTRequestBuildingAndResponseParsing() async throws {
        let responseJSON = """
        {
          "candidates": [
            {
              "content": {
                "parts": [
                  {
                    "text": "打开 Safari。",
                    "audioTranscription": {
                      "text": "打开 Safari。"
                    }
                  }
                ],
                "role": "model"
              },
              "finishReason": "STOP"
            }
          ]
        }
        """
        let transport = ScriptedHTTPTransport(steps: [.response(statusCode: 200, body: responseJSON)])
        let provider = GeminiTranscribeSTTProvider(
            endpointURL: URL(string: "https://generativelanguage.googleapis.com/v1beta")!,
            model: "gemini-transcribe-1",
            apiKey: "  fake-gemini-key  ",
            language: "zh",
            transport: transport
        )

        let result = try await provider.transcribe(wavData: sampleWAV)
        #expect(result.text == "打开 Safari。")
        #expect(result.provider == .cloudGemini)

        let requests = await transport.capturedRequests
        #expect(requests.count == 1)
        let req = try #require(requests.first)
        #expect(req.httpMethod == "POST")
        #expect(req.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-transcribe-1:generateContent")
        #expect(req.url?.query == nil)
        #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == "fake-gemini-key")
        #expect(req.value(forHTTPHeaderField: "Content-Type") == "application/json")

        let bodyData = try #require(req.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        let contents = try #require(json["contents"] as? [[String: Any]])
        let parts = try #require(contents.first?["parts"] as? [[String: Any]])
        let inlineData = try #require(parts.first?["inlineData"] as? [String: Any])
        #expect(inlineData["mimeType"] as? String == "audio/wav")
        #expect(inlineData["data"] as? String == sampleWAV.base64EncodedString())

        let genConfig = try #require(json["generationConfig"] as? [String: Any])
        let audioConfig = try #require(genConfig["audioTranscriptionConfig"] as? [String: Any])
        #expect(audioConfig["mode"] as? String == "SMART")
        #expect(audioConfig["languageCodes"] as? [String] == ["cmn-Hans-CN", "en-US"])
    }

    @Test("GeminiTranscribeSTTProvider omits languageCodes when sttLanguage is auto or empty, and accepts full :generateContent URL")
    func geminiSTTAutoLanguageAndFullEndpointURL() async throws {
        let responseJSON = #"{"candidates":[{"content":{"parts":[{"audioTranscription":{"text":"Open GitHub"}}]}}]}"#
        let transport = ScriptedHTTPTransport(steps: [.response(statusCode: 200, body: responseJSON)])
        let fullURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-transcribe-1:generateContent")!

        let provider = GeminiTranscribeSTTProvider(
            endpointURL: fullURL,
            model: "gemini-transcribe-1",
            apiKey: "fake-gemini-key",
            language: "auto",
            transport: transport
        )

        let result = try await provider.transcribe(wavData: sampleWAV)
        #expect(result.text == "Open GitHub")

        let req = try #require((await transport.capturedRequests).first)
        #expect(req.url?.absoluteString == fullURL.absoluteString)
        let bodyData = try #require(req.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        let genConfig = try #require(json["generationConfig"] as? [String: Any])
        let audioConfig = try #require(genConfig["audioTranscriptionConfig"] as? [String: Any])
        #expect(audioConfig["mode"] as? String == "SMART")
        #expect(audioConfig["languageCodes"] == nil)
    }

    @Test("GeminiTranscribeSTTProvider cleans noise, throws emptyTranscript/emptyAudio/missingAPIKey, without retries")
    func geminiSTTErrorsAndRetryPolicy() async throws {
        // 1. Empty audio rejected before transport
        let emptyTransport = ScriptedHTTPTransport(steps: [])
        let emptyProvider = GeminiTranscribeSTTProvider(
            endpointURL: URL(string: "https://generativelanguage.googleapis.com/v1beta")!,
            model: "gemini-transcribe-1",
            apiKey: "fake-key",
            transport: emptyTransport
        )
        await #expect(throws: STTError.emptyAudio) {
            _ = try await emptyProvider.transcribe(wavData: Data(repeating: 0, count: 44))
        }
        #expect(await emptyTransport.capturedRequests.isEmpty)

        // 2. Missing key rejected before transport
        let noKeyProvider = GeminiTranscribeSTTProvider(
            endpointURL: URL(string: "https://generativelanguage.googleapis.com/v1beta")!,
            model: "gemini-transcribe-1",
            apiKey: "   ",
            transport: emptyTransport
        )
        await #expect(throws: STTError.missingAPIKey(envVar: "GEMINI_API_KEY")) {
            _ = try await noKeyProvider.transcribe(wavData: sampleWAV)
        }
        #expect(await emptyTransport.capturedRequests.isEmpty)

        // 3. Noise-only transcript throws emptyTranscript with 0 retries
        let noiseTransport = ScriptedHTTPTransport(steps: [
            .response(statusCode: 200, body: #"{"candidates":[{"content":{"parts":[{"text":"[BLANK_AUDIO] ♪"}]}}]}"#),
        ])
        let noiseProvider = GeminiTranscribeSTTProvider(
            endpointURL: URL(string: "https://generativelanguage.googleapis.com/v1beta")!,
            model: "gemini-transcribe-1",
            apiKey: "fake-key",
            transport: noiseTransport
        )
        await #expect(throws: STTError.emptyTranscript) {
            _ = try await noiseProvider.transcribe(wavData: sampleWAV)
        }
        #expect((await noiseTransport.capturedRequests).count == 1)

        for failure: ScriptedHTTPTransport.Step in [.response(statusCode: 429, body: "{}"),
            .response(statusCode: 503, body: "{}"), .error(URLError(.timedOut))] {
            let transport = ScriptedHTTPTransport(steps: [failure, failure])
            let provider = GeminiTranscribeSTTProvider(endpointURL: URL(string: "https://mock.invalid")!,
                apiKey: "mock", transport: transport)
            await #expect(throws: STTError.self) { _ = try await provider.transcribe(wavData: sampleWAV) }
            #expect(await transport.capturedRequests.count == 1)
        }

        // 6. 400/401/403 fail immediately (0 retries) and redact echoed Gemini key
        for status in [400, 401, 403] {
            let authTransport = ScriptedHTTPTransport(steps: [
                .response(statusCode: status, body: #"{"error":"bad key AIzaSyDummySecretValue123456"}"#),
            ])
            let authProvider = GeminiTranscribeSTTProvider(
                endpointURL: URL(string: "https://generativelanguage.googleapis.com/v1beta")!,
                model: "gemini-transcribe-1",
                apiKey: "fake-key",
                    transport: authTransport
            )
            do {
                _ = try await authProvider.transcribe(wavData: sampleWAV)
                Issue.record("Expected HTTP \(status) error")
            } catch let STTError.httpError(code, message) {
                #expect(code == status)
                #expect(!message.contains("AIzaSyDummySecretValue123456"))
                #expect(message.contains("[REDACTED]"))
            }
            #expect((await authTransport.capturedRequests).count == 1)
        }

        let cancelledTransport = ScriptedHTTPTransport(steps: [
            .error(URLError(.cancelled)),
        ])
        let cancelledProvider = GeminiTranscribeSTTProvider(
            endpointURL: URL(string: "https://generativelanguage.googleapis.com/v1beta")!,
            model: "gemini-transcribe-1",
            apiKey: "fake-key",
            transport: cancelledTransport
        )
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledProvider.transcribe(wavData: sampleWAV)
        }
        #expect((await cancelledTransport.capturedRequests).count == 1)
    }

    @Test func textAXThenVisionUsesConfiguredModels() async throws {
        var config = AppConfig.default
        config.activeProvider = .cliBridge
        config.routing = try JSONDecoder().decode(RoutingConfig.self, from:
            Data(#"{"textAXProvider":"openAICompatible","visionProvider":"gemini"}"#.utf8))
        let transport = ScriptedHTTPTransport(steps: [
            .response(statusCode: 200, body: #"{"choices":[{"message":{"reasoning_content":"ignore","content":"[{\"action\":\"look\"}]"}}]}"#),
            .response(statusCode: 200, body: #"{"candidates":[{"content":{"parts":[{"text":"[{\"action\":\"clickElement\",\"id\":1}]"}]}}]}"#),
            .response(statusCode: 200, body: #"{"choices":[{"message":{"content":"not an action"}}]}"#)
        ])
        let router = ConfiguredAIProviderRouter(config: config,
            environment: ["DEEPSEEK_API_KEY": "mock", "GEMINI_API_KEY": "mock"],
            secretStore: InMemorySecretStore(), transport: transport)
        try #require(!router.isSlowBrain)
        let trace = TurnLatency()
        try await TurnLatency.$current.withValue(trace) {
            let first = try await router.planActions(userCommand: "查找", perception: samplePerception, optionalVisionJPEG: nil)
            #expect(first == [.look(roi: nil)])
            let next = try await router.planActions(userCommand: "查找", perception: samplePerception, optionalVisionJPEG: Data([1]))
            #expect(next == [.clickElement(id: 1)])
        }
        let paths = await transport.capturedRequests.map { $0.url?.path }
        #expect(paths == ["/v1/chat/completions", "/v1beta/models/gemini-helium:generateContent"])
        #expect(trace.summary.contains("plannerModel=openAICompatible/deepseek-chat>gemini/gemini-helium"))
        #expect(trace.summary.contains("plannerRoute=textAX/openAICompatible>vision/gemini"))
        #expect(trace.summary.contains("turnId=" + trace.turnId))
        await #expect(throws: AIProviderError.self) {
            _ = try await router.planActions(userCommand: "查找", perception: samplePerception, optionalVisionJPEG: nil)
        }
    }

    @Test func explicitNonGeminiModeDoesNotSilentlyUseGemini() async throws {
        var config = AppConfig.default
        config.activeProvider = .openAICompatible
        config.routing = try JSONDecoder().decode(RoutingConfig.self, from:
            Data(#"{"textAXProvider":"openAICompatible"}"#.utf8))
        let transport = ScriptedHTTPTransport(steps: [])
        let router = ConfiguredAIProviderRouter(config: config, environment: ["GEMINI_API_KEY": "mock"],
            secretStore: InMemorySecretStore(), transport: transport)
        await #expect(throws: AIProviderError.missingAPIKey("DEEPSEEK_API_KEY")) {
            _ = try await router.planActions(userCommand: "查找", perception: samplePerception, optionalVisionJPEG: nil)
        }
        #expect(await transport.capturedRequests.isEmpty)
    }

    @Test("Single GEMINI_API_KEY in InMemorySecretStore powers STT, text planning, and vision planning", arguments: [false, true])
    func singleGeminiKeyDrivesFullStackViaSecretStore(staleRoutes: Bool) async throws {
        let store = InMemorySecretStore(["GEMINI_API_KEY": "kc-unified-gemini-key"])
        var config = AppConfig.default
        if staleRoutes {
            config.providers.gemini.model = "gemini-4-hydrogen" // saved legacy default, no explicit fallbacks
            config.routing = try JSONDecoder().decode(RoutingConfig.self, from:
                Data(#"{"textAXProvider":"openAICompatible","visionProvider":"openAICompatible"}"#.utf8))
        }
        #expect(config.effectiveTextProvider == .gemini)

        // 1. STT via HybridSTTProvider
        let sttTransport = ScriptedHTTPTransport(steps: [
            .response(statusCode: 200, body: #"{"candidates":[{"content":{"parts":[{"text":"点击搜索"}]}}]}"#),
        ])
        let hybridSTT = HybridSTTProvider(
            config: config.voice,
            environment: [:],
            secretStore: store,
            transport: sttTransport,
            cloudRetryDelayNanoseconds: 0
        )
        #expect(hybridSTT.makeLiveProvider() == nil)
        let trace = TurnLatency()
        let sttResult = try await TurnLatency.$current.withValue(trace) {
            try await hybridSTT.transcribe(wavData: sampleWAV)
        }
        for field in ["secretResolveMs", "sttPreHTTPMs"] {
            #expect(trace.summary.contains(field + "=") && !trace.summary.contains(field + "=na"))
        }
        #expect(trace.summary.contains("secretCacheHit=false"))
        #expect(sttResult.text == "点击搜索")
        #expect(sttResult.provider == .cloudGemini)
        let sttReq = try #require((await sttTransport.capturedRequests).first)
        #expect(sttReq.value(forHTTPHeaderField: "x-goog-api-key") == "kc-unified-gemini-key")
        #expect(sttReq.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-transcribe-1:generateContent")

        // 2. Text planning + Vision planning via ConfiguredAIProviderRouter
        let aiTransport = ScriptedHTTPTransport(steps: [
            .response(
                statusCode: 200,
                body: #"{"candidates":[{"content":{"parts":[{"text":"internal thought","thought":true},{"text":"[{\"action\":\"clickElement\",\"id\":1}]"}]}}]}"#
            ),
            .response(
                statusCode: 200,
                body: #"{"candidates":[{"content":{"parts":[{"text":"[{\"action\":\"openApp\",\"target\":\"Safari\"}]"}]}}]}"#
            ),
        ])
        let router = ConfiguredAIProviderRouter(
            config: config,
            environment: [:],
            secretStore: store,
            transport: aiTransport
        )
        let textActions = try await router.planActions(
            userCommand: "点击搜索",
            perception: samplePerception,
            optionalVisionJPEG: nil
        )
        #expect(textActions == [.clickElement(id: 1)])

        let visionActions = try await router.planActions(
            userCommand: "打开 Safari",
            perception: samplePerception,
            optionalVisionJPEG: Data([0xFF, 0xD8, 0xFF])
        )
        #expect(visionActions == [.openApp(nameOrBundleId: "Safari")])

        let aiRequests = await aiTransport.capturedRequests
        #expect(aiRequests.count == 2)
        for req in aiRequests {
            #expect(req.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-helium:generateContent")
            #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == "kc-unified-gemini-key")
            #expect(req.url?.query == nil)
        }
        let visionBody = String(decoding: aiRequests[1].httpBody ?? Data(), as: UTF8.self)
        #expect(visionBody.contains("image/jpeg"))
    }

    @Test("Legacy /audio/transcriptions config remains backward-compatible with CloudWhisperSTTProvider")
    func legacyWhisperEndpointStillRoutesToCloudWhisper() async throws {
        var legacyVoice = AppConfig.default.voice
        legacyVoice.sttEndpointURL = "https://api.groq.com/openai/v1/audio/transcriptions"
        legacyVoice.sttModel = "whisper-large-v3-turbo"
        legacyVoice.sttAPIKeyEnv = "GROQ_API_KEY"

        let transport = ScriptedHTTPTransport(steps: [
            .response(statusCode: 200, body: #"{"text":"打开备忘录"}"#),
        ])
        let hybrid = HybridSTTProvider(
            config: legacyVoice,
            environment: ["GROQ_API_KEY": "legacy-groq-key"],
            secretStore: InMemorySecretStore(),
            transport: transport,
            cloudRetryDelayNanoseconds: 0
        )

        let result = try await hybrid.transcribe(wavData: sampleWAV)
        #expect(result.text == "打开备忘录")
        #expect(result.provider == .cloudOpenAICompatible)
        let req = try #require((await transport.capturedRequests).first)
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer legacy-groq-key")
    }

    @Test func futureGeminiThinkingFallback() {
        let future = GeminiProvider.buildGenerationConfig(forModel: " GEMINI-5-flash-preview ")
        #expect((future["thinkingConfig"] as? [String: String])?["thinkingLevel"] == "LOW")
        #expect(future["temperature"] as? Int == 0)
        #expect(GeminiProvider.buildGenerationConfig(forModel: "other-gemini-5")["thinkingConfig"] == nil)
    }

    @Test func heliumLowThinking() {
        let config = GeminiProvider.buildGenerationConfig(forModel: "gemini-helium")
        #expect((config["thinkingConfig"] as? [String: String])?["thinkingLevel"] == "LOW")
        #expect(config["maxOutputTokens"] as? Int == 4096)
        #expect(config["temperature"] == nil)
    }

    @Test("GeminiProvider enforces thinkingLevel=LOW, maxOutputTokens=4096, and forbids unsupported params for gemini-4-hydrogen and gemini-3.8-flash")
    func gemini4And38LowLatencyThinkingConfigGuardrails() async throws {
        let okResponse = #"{"candidates":[{"content":{"parts":[{"text":"reasoning...","thought":true},{"text":"[{\"action\":\"clickElement\",\"id\":1}]"}]}}]}"#

        // 1. gemini-4-hydrogen: thinkingLevel=LOW, maxOutputTokens=4096, omit temperature/topP/topK & forbidden params
        let g4Transport = ScriptedHTTPTransport(steps: [.response(statusCode: 200, body: okResponse)])
        let g4Provider = GeminiProvider(
            config: ProviderEndpointConfig(
                baseURL: "https://generativelanguage.googleapis.com/v1beta",
                model: "gemini-4-hydrogen",
                apiKeyEnv: "GEMINI_API_KEY"
            ),
            apiKey: "fake-g4-key",
            transport: g4Transport
        )
        let g4Actions = try await g4Provider.planActions(
            userCommand: "点击搜索",
            perception: samplePerception,
            optionalVisionJPEG: nil
        )
        #expect(g4Actions == [.clickElement(id: 1)])

        let g4Req = try #require((await g4Transport.capturedRequests).first)
        let g4BodyData = try #require(g4Req.httpBody)
        let g4JSON = try #require(try JSONSerialization.jsonObject(with: g4BodyData) as? [String: Any])
        let g4Gen = try #require(g4JSON["generationConfig"] as? [String: Any])
        let g4Thinking = try #require(g4Gen["thinkingConfig"] as? [String: Any])
        #expect(g4Thinking["thinkingLevel"] as? String == "LOW")
        #expect(g4Thinking["thinkingBudget"] == nil)
        #expect(g4Gen["maxOutputTokens"] as? Int == 4096)
        #expect(g4Gen["responseMimeType"] as? String == "application/json")
        #expect(g4Gen["temperature"] == nil)
        #expect(g4Gen["topP"] == nil)
        #expect(g4Gen["topK"] == nil)
        #expect(g4Gen["frequencyPenalty"] == nil)
        #expect(g4Gen["presencePenalty"] == nil)
        #expect(g4Gen["candidateCount"] == nil)

        // 2. gemini-3.8-flash fallback: thinkingLevel=LOW, maxOutputTokens=4096, no forbidden params
        let g38Transport = ScriptedHTTPTransport(steps: [.response(statusCode: 200, body: okResponse)])
        let g38Provider = GeminiProvider(
            config: ProviderEndpointConfig(
                baseURL: "https://generativelanguage.googleapis.com/v1beta",
                model: "gemini-3.8-flash",
                apiKeyEnv: "GEMINI_API_KEY"
            ),
            apiKey: "fake-g38-key",
            transport: g38Transport
        )
        let g38Actions = try await g38Provider.planActions(
            userCommand: "点击搜索",
            perception: samplePerception,
            optionalVisionJPEG: nil
        )
        #expect(g38Actions == [.clickElement(id: 1)])

        let g38Req = try #require((await g38Transport.capturedRequests).first)
        let g38BodyData = try #require(g38Req.httpBody)
        let g38JSON = try #require(try JSONSerialization.jsonObject(with: g38BodyData) as? [String: Any])
        let g38Gen = try #require(g38JSON["generationConfig"] as? [String: Any])
        let g38Thinking = try #require(g38Gen["thinkingConfig"] as? [String: Any])
        #expect(g38Thinking["thinkingLevel"] as? String == "LOW")
        #expect(g38Thinking["thinkingBudget"] == nil)
        #expect(g38Gen["maxOutputTokens"] as? Int == 4096)
        #expect(g38Gen["frequencyPenalty"] == nil)
        #expect(g38Gen["presencePenalty"] == nil)
        #expect(g38Gen["candidateCount"] == nil)

        // 3. Failure path: thought-only response throws AIProviderError.emptyResponse
        let thoughtOnlyTransport = ScriptedHTTPTransport(steps: [
            .response(statusCode: 200, body: #"{"candidates":[{"content":{"parts":[{"text":"only thought","thought":true}]}}]}"#),
        ])
        let thoughtOnlyProvider = GeminiProvider(
            config: ProviderEndpointConfig(
                baseURL: "https://generativelanguage.googleapis.com/v1beta",
                model: "gemini-4-hydrogen",
                apiKeyEnv: "GEMINI_API_KEY"
            ),
            apiKey: "fake-g4-key",
            transport: thoughtOnlyTransport
        )
        await #expect(throws: AIProviderError.emptyResponse) {
            _ = try await thoughtOnlyProvider.planActions(
                userCommand: "点击搜索",
                perception: samplePerception,
                optionalVisionJPEG: nil
            )
        }
    }
}

extension GeminiUnifiedArchitectureTests {
    @Test func sanitizedHTTPDetail() {
        let data = Data(#"{"error":{"status":"UNAVAILABLE","code":503,"message":"Model overloaded. try again https://private.invalid/?key=secret open Safari 用户指令"}}"#.utf8)
        let detail = GeminiProvider.httpDetail(data, excluding: ["try again", "secret"])
        #expect(!detail.contains("try again"))
        #expect(detail.contains("UNAVAILABLE") && detail.contains("503") && detail.contains("Model overloaded"))
        #expect(!detail.contains("private") && !detail.contains("secret") && !detail.contains("Safari"))
        #expect(detail.utf8.count <= 120 && detail.allSatisfy(\.isASCII))
        #expect(GeminiProvider.httpDetail(Data("private".utf8)).isEmpty)
    }

    @Test func prewarmUsesBatchCacheWithoutHTTP() async throws {
        let base = InMemorySecretStore(["GEMINI_API_KEY": "fixture"])
        let transport = ScriptedHTTPTransport(steps: [.response(statusCode: 200, body: #"{"candidates":[{"content":{"parts":[{"text":"测试"}]}}]}"#)])
        let provider = HybridSTTProvider(config: AppConfig.default.voice, environment: [:],
            secretStore: CachedSecretStore(base: base), transport: transport)
        provider.prewarmSecret()
        try base.delete(account: "GEMINI_API_KEY")
        #expect(await transport.capturedRequests.isEmpty)
        let trace = TurnLatency()
        _ = try await TurnLatency.$current.withValue(trace) { try await provider.transcribe(wavData: sampleWAV) }
        #expect(trace.summary.contains("secretCacheHit=true"))
        #expect(await transport.capturedRequests.count == 1)
    }

    @Test(arguments: ["gemini-4-hydrogen", "gemini-3.8-flash"])
    func legacyPlannerOrder(primary: String) async throws {
        for custom in [nil, [], ["gemini-custom"]] as [[String]?] {
            var config = AppConfig.default
            config.providers.gemini.model = primary
            config.providers.gemini.fallbackModels = custom
            let saved = try JSONEncoder().encode(config)
            let transport = ScriptedHTTPTransport(steps: Array(repeating: .response(statusCode: 503, body: ""), count: 3))
            let router = ConfiguredAIProviderRouter(config: try JSONDecoder().decode(AppConfig.self, from: saved),
                environment: ["GEMINI_API_KEY": "mock"], secretStore: InMemorySecretStore(), transport: transport)
            _ = try? await router.planActions(userCommand: "fixture", perception: samplePerception, optionalVisionJPEG: nil)
            let expected = custom.map { [primary] + $0 } ?? ["gemini-helium", "gemini-3.8-flash", "gemini-4-hydrogen"]
            #expect(await transport.capturedRequests.map { $0.url?.lastPathComponent } == expected.map { $0 + ":generateContent" })
        }
    }

    @Test(arguments: [false, true]) func weightedBudgetAndRecovery(fast: Bool) async throws {
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let health = PlannerModelHealth(now: { clock.withLock { $0 } })
        let durations = fast ? [800,6000,6000,800,5200,5997] : [5000,5000,4000,800,5200,6000]
        let failures = Array(repeating: ScriptedHTTPTransport.Step.response(statusCode: 503, body: ""), count: 5)
        let transport = ScriptedHTTPTransport(steps: failures + [.error(URLError(.timedOut))]) { n in
            clock.withLock { $0 += .milliseconds(durations[min(n,6)-1]) }
        }
        let provider = GeminiProvider(config: AppConfig.default.providers.gemini, apiKey: "mock", transport: transport, health: health)
        for _ in 0..<3 {
            _ = try? await provider.planTask(userCommand: "fixture", perception: samplePerception, optionalVisionJPEG: nil)
        }
        let requests = await transport.capturedRequests
        let budgets = fast ? [5000,6000,6000,6000,5200,6000] : [5000,5000,4000,6000,5200,6000]
        #expect(requests.map { Int($0.timeoutInterval * 1000) } == budgets)
        #expect(requests.map { $0.url?.lastPathComponent } == ["helium","3.8-flash","4-hydrogen","3.8-flash","4-hydrogen","4-hydrogen"].map { "gemini-\($0):generateContent" })
    }

    @Test func plannerHealth() async throws {
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let health = PlannerModelHealth(now: { clock.withLock { $0 } })
        let ok = ScriptedHTTPTransport.Step.response(statusCode: 200,
            body: #"{"candidates":[{"content":{"parts":[{"text":"[{\"action\":\"look\"}]" }]}}]}"#)
        let transport = ScriptedHTTPTransport(steps: [
            .response(statusCode: 503, body: ""), .error(URLError(.timedOut)), ok,
            ok, ok, ok
        ])
        var config = AppConfig.default.providers.gemini
        config.model = "gemini-a"
        config.fallbackModels = ["gemini-b", "gemini-c"]
        func plan() async throws {
            let provider = GeminiProvider(config: config, apiKey: "mock", transport: transport, health: health)
            _ = try await provider.planActions(userCommand: "fixture", perception: samplePerception, optionalVisionJPEG: nil)
        }
        try await plan()
        clock.withLock { $0 += .seconds(239) }
        try await plan()
        health.demote("gemini-c")
        try await plan()
        clock.withLock { $0 += .seconds(1) }
        try await plan()
        #expect(health.cooling(in: ["gemini-a", "gemini-b", "gemini-c"]) == ["gemini-c"])
        let paths = await transport.capturedRequests.map { $0.url?.lastPathComponent }
        #expect(paths == ["a", "b", "c", "c", "b", "a"].map { "gemini-\($0):generateContent" })
    }

    @Test func batchDefaultAndExplicitLiveOverride() throws {
        let encoded = try JSONEncoder().encode(AppConfig.default.voice)
        var fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        fields.removeValue(forKey: "enableLiveSTT")
        let legacy = try JSONDecoder().decode(VoiceConfig.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(!legacy.enableLiveSTT)
        fields["enableLiveSTT"] = true
        let enabled = try JSONDecoder().decode(VoiceConfig.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(enabled.enableLiveSTT)
    }

    @Test(arguments: [503, 429, 404, -1001])
    func plannerFallbackAndMetrics(status: Int) async throws {
        let failure: ScriptedHTTPTransport.Step = status < 0 ? .error(URLError(.timedOut)) :
            .response(statusCode: status, body: "privateFixture")
        let steps = [failure]
        let transport = ScriptedHTTPTransport(steps: steps + [
            .response(statusCode: 200, body: #"{"candidates":[{"content":{"parts":[{"text":"[{\"action\":\"clickElement\",\"id\":1}]"}]}}]}"#)
        ])
        let config = try JSONDecoder().decode(ProviderEndpointConfig.self, from: Data(
            #"{"model":"gemini-main","fallbackModels":["gemini-main","gemini-future"],"baseURL":"https://mock.invalid","apiKeyEnv":"GEMINI_API_KEY"}"#.utf8))
        let trace = TurnLatency()
        let provider = GeminiProvider(config: config, apiKey: "mock", transport: transport)
        let actions = try await TurnLatency.$current.withValue(trace) {
            try await provider.planActions(userCommand: "fixture", perception: samplePerception, optionalVisionJPEG: Data([1]))
        }
        #expect(actions.count == 1)
        let requests = await transport.capturedRequests
        #expect(requests.count == steps.count + 1)
        #expect(requests.last?.url?.path == "/models/gemini-future:generateContent")
        for request in requests {
            #expect(request.timeoutInterval == 6)
            let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
            let generation = try #require(body["generationConfig"] as? [String: Any])
            #expect(generation["maxOutputTokens"] as? Int == 4096)
            #expect((generation["thinkingConfig"] as? [String: String])?["thinkingLevel"] == "LOW")
            #expect(String(decoding: request.httpBody!, as: UTF8.self).contains("inlineData"))
        }
        let statuses = steps.map { _ in status < 0 ? "timeout" : String(status) } + ["200"]
        #expect(trace.summary.contains("llmHTTPStatus=" + statuses.joined(separator: ">")))
        #expect(trace.summary.contains("fallbackModelUsed=gemini-future"))
        let expected = "gemini-main"
        #expect(trace.summary.contains("demotedModels=" + expected))
        #expect(trace.summary.contains("llmAttemptCount=\(requests.count)"))
    }

    @Test func plannerRecoversFromBadResponses() async throws {
        let failures: [ScriptedHTTPTransport.Step] = [
            .error(URLError(.networkConnectionLost)), .response(statusCode: 200, body: "{}"),
            .response(statusCode: 200, body: "{"),
            .response(statusCode: 200, body: #"{"candidates":[{"content":{"parts":[{"text":"[{"}]}}]}"#)
        ]
        for failure in failures {
            let transport = ScriptedHTTPTransport(steps: [failure,
                .response(statusCode: 200, body: #"{"candidates":[{"content":{"parts":[{"text":"[{\"action\":\"clickElement\",\"id\":1}]"}]}}]}"#)])
            let provider = GeminiProvider(config: AppConfig.default.providers.gemini, apiKey: "mock",
                                          transport: transport, health: PlannerModelHealth())
            let actions = try await provider.planActions(userCommand: "fixture", perception: samplePerception, optionalVisionJPEG: nil)
            #expect(actions.count == 1)
            #expect(await transport.capturedRequests.count == 2)
        }
    }

    @Test func plannerExhaustionAndAuthStop() async throws {
        for code in [503, 401] {
            let transport = ScriptedHTTPTransport(steps: Array(repeating: .response(statusCode: code, body: "privateFixture"), count: 6))
            let provider = GeminiProvider(config: AppConfig.default.providers.gemini, apiKey: "mock", transport: transport)
            do {
                _ = try await provider.planActions(userCommand: "fixture", perception: samplePerception, optionalVisionJPEG: nil)
                Issue.record("Expected HTTP failure")
            } catch let AIProviderError.httpError(status, message) {
                #expect(status == code)
                #expect(!message.contains("privateFixture"))
                if code == 503 { #expect(message.contains("3 次")) }
            }
            #expect(await transport.capturedRequests.count == (code == 503 ? 3 : 1))
        }
    }
}

extension GeminiUnifiedArchitectureTests {
    @Test func cancelledPlannerDoesNotReportTimeoutOrRetry() async throws {
        let transport = ScriptedHTTPTransport(steps: [.error(URLError(.cancelled))])
        let provider = GeminiProvider(config: AppConfig.default.providers.gemini, apiKey: "mock", transport: transport)
        let trace = TurnLatency()
        await #expect(throws: CancellationError.self) {
            _ = try await TurnLatency.$current.withValue(trace) {
                try await provider.planActions(userCommand: "fixture", perception: samplePerception, optionalVisionJPEG: nil)
            }
        }
        #expect(trace.summary.contains("demotedModels=none"))
        #expect(trace.summary.contains("llmHTTPStatus=cancelled"))
        #expect(await transport.capturedRequests.count == 1)
    }
}
