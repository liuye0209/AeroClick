import CoreGraphics
import Foundation
import Testing
@testable import AeroClick

private actor AIProviderMockTransport: HTTPDataTransport {
    var capturedRequests: [URLRequest] = []
    var responseData: Data
    var statusCode: Int

    init(responseJSON: String, statusCode: Int = 200) {
        self.responseData = Data(responseJSON.utf8)
        self.statusCode = statusCode
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        capturedRequests.append(request)
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://example.com")!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        return (responseData, response)
    }
}

@Suite("AIProvider & PureActionJSONParser")
struct AIProviderTests {
    private let samplePerception = CompiledPerception(
        appName: "WeChat",
        bundleIdentifier: "com.tencent.xinWeChat",
        windowTitle: "微信",
        windowAXFrame: CGRect(x: 0, y: 0, width: 1000, height: 700),
        elementMap: .empty,
        manifest: "[1] btn \"发送\" | [2] input \"输入消息\"",
        estimatedTokens: 12,
        axNodeCount: 2,
        ocrLineCount: 0,
        fusedElementCount: 2,
        ocrElapsedMilliseconds: 10,
        axTimedOutOrUnavailable: false
    )

    @Test("PureActionJSONParser parses all pure action types including fenced JSON arrays")
    func parsesAllPureActionTypes() throws {
        let raw = """
        ```json
        [
          {"action": "openApp", "target": "WeChat"},
          {"action": "openURL", "url": "https://github.com"},
          {"action": "clickElement", "id": 1, "button": "left", "highRisk": false},
          {"action": "shortcut", "name": "find", "query": "张三", "submit": true},
          {"action": "typeText", "text": "你好"},
          {"action": "hotkey", "key": "return", "modifiers": ["command"]},
          {"action": "scrollUntilText", "query": "文件传输助手", "direction": "down", "maxSteps": 4},
          {"action": "look", "roi": {"x": 100, "y": 200, "width": 300, "height": 400}},
          {"action": "wait", "milliseconds": 150}
        ]
        ```
        """

        let actions = try PureActionJSONParser.parse(raw)
        #expect(actions == [
            .openApp(nameOrBundleId: "WeChat"),
            .openURL(url: "https://github.com"),
            .clickElement(id: 1, button: .left, highRisk: false),
            .shortcut(.find, query: "张三", submit: true, highRisk: false),
            .typeText("你好", highRisk: false),
            .hotkey(key: "return", modifiers: [.command], highRisk: false),
            .scrollUntilText(query: "文件传输助手", direction: .down, at: nil, maxSteps: 4, settleMilliseconds: 220),
            .look(roi: NormalizedRect(x: 100, y: 200, width: 300, height: 400)),
            .wait(milliseconds: 150),
        ])
    }

    @Test("PureActionJSONParser rejects conversational text and unknown action names")
    func rejectsChatProseAndUnknownActions() {
        #expect(throws: AIProviderError.self) {
            _ = try PureActionJSONParser.parse("好的，我这就帮你点击发送按钮！")
        }
        #expect(throws: AIProviderError.self) {
            _ = try PureActionJSONParser.parse("[{\"action\": \"speakToUser\", \"text\": \"hello\"}]")
        }
        #expect(throws: AIProviderError.self) {
            _ = try PureActionJSONParser.parse("{}")
        }
    }

    @Test("OpenAICompatibleProvider pins static system prompt, omits image by default, and attaches JPEG only on look")
    func openAICompatibleProviderRequestAndParse() async throws {
        let content = #"[{"action":"clickElement","id":1}]"#
        let escapedContent = content.replacingOccurrences(of: "\"", with: "\\\"")
        let mockJSON = #"{"choices":[{"message":{"content":"\#(escapedContent)"}}]}"#
        let transport = AIProviderMockTransport(responseJSON: mockJSON)

        let provider = OpenAICompatibleProvider(
            config: ProviderEndpointConfig(
                baseURL: "https://api.deepseek.com/v1",
                model: "deepseek-chat",
                apiKeyEnv: "OPENAI_API_KEY"
            ),
            apiKey: "sk-test",
            transport: transport
        )

        // Text-only SoM turn (zero image)
        let actions = try await provider.planActions(
            userCommand: "点击发送",
            perception: samplePerception,
            optionalVisionJPEG: nil
        )
        #expect(actions == [.clickElement(id: 1)])

        // On-demand vision turn with JPEG
        _ = try await provider.planActions(
            userCommand: "看图找图标",
            perception: samplePerception,
            optionalVisionJPEG: Data([0xFF, 0xD8, 0xFF])
        )

        let requests = await transport.capturedRequests
        #expect(requests.count == 2)
        #expect(requests[0].url?.absoluteString == "https://api.deepseek.com/v1/chat/completions")
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")

        let firstBody = String(decoding: requests[0].httpBody ?? Data(), as: UTF8.self)
        #expect(firstBody.contains("JSON"))
        #expect(!firstBody.contains("data:image/jpeg;base64,"))

        let secondBody = String(decoding: requests[1].httpBody ?? Data(), as: UTF8.self)
        #expect(secondBody.contains("data:image/jpeg;base64,"))
    }

    @Test("GeminiProvider sends systemInstruction + JSON mimeType and parses action array")
    func geminiProviderRequestAndParse() async throws {
        let mockJSON = #"{"candidates":[{"content":{"parts":[{"text":"[{\"action\":\"look\"}]"}]}}]}"#
        let transport = AIProviderMockTransport(responseJSON: mockJSON)

        let provider = GeminiProvider(
            config: ProviderEndpointConfig(
                baseURL: "https://generativelanguage.googleapis.com/v1beta",
                model: "gemini-2.5-flash",
                apiKeyEnv: "GEMINI_API_KEY"
            ),
            apiKey: "gm-test",
            transport: transport
        )

        let actions = try await provider.planActions(
            userCommand: "看一下右下角",
            perception: samplePerception,
            optionalVisionJPEG: nil
        )
        #expect(actions == [.look(roi: nil)])

        let requests = await transport.capturedRequests
        #expect(requests.count == 1)
        #expect(requests[0].url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent")
        #expect(requests[0].value(forHTTPHeaderField: "x-goog-api-key") == "gm-test")
        let body = String(decoding: requests[0].httpBody ?? Data(), as: UTF8.self)
        #expect(body.contains("application/json"))
        #expect(body.contains("systemInstruction"))
    }

    @Test("CLIBridgeProvider invokes local subprocess and parses pure action JSON stdout")
    func cliBridgeProviderExecutesLocalCommand() async throws {
        let provider = CLIBridgeProvider(
            config: CLIBridgeConfig(
                executablePath: "/bin/sh",
                arguments: ["-c", "printf '[{\"action\":\"openApp\",\"target\":\"WeChat\"}]'"],
                timeoutSeconds: 5
            )
        )

        let actions = try await provider.planActions(
            userCommand: "打开微信",
            perception: samplePerception,
            optionalVisionJPEG: nil
        )
        #expect(actions == [.openApp(nameOrBundleId: "WeChat")])
        #expect(provider.isSlowBrain == true)
    }

    @Test("CLIBridgeProvider terminates subprocess promptly when Swift Task is cancelled")
    func cliBridgeProviderCancelsPromptly() async {
        let provider = CLIBridgeProvider(
            config: CLIBridgeConfig(
                executablePath: "/bin/sh",
                arguments: ["-c", "sleep 5; printf '[]'"],
                timeoutSeconds: 10
            )
        )

        let start = CFAbsoluteTimeGetCurrent()
        let task = Task {
            try await provider.planActions(
                userCommand: "长任务",
                perception: samplePerception,
                optionalVisionJPEG: nil
            )
        }
        try? await Task.sleep(nanoseconds: 60_000_000)
        task.cancel()
        _ = await task.result
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        #expect(elapsed < 2.0)
    }

    @Test("ConfiguredAIProviderRouter throws explicit unsupportedProvider for .claude instead of falling back to DeepSeek")
    func claudeProviderThrowsExplicitUnsupportedError() async {
        var config = AppConfig.default
        config.activeProvider = .claude
        let transport = AIProviderMockTransport(responseJSON: #"{"choices":[{"message":{"content":"[]"}}]}"#)
        let router = ConfiguredAIProviderRouter(
            config: config,
            environment: [
                "DEEPSEEK_API_KEY": "sk-deepseek-should-not-be-used",
                "OPENAI_API_KEY": "sk-openai-should-not-be-used",
                "ANTHROPIC_API_KEY": "sk-ant-test",
            ],
            transport: transport
        )

        do {
            _ = try await router.planActions(
                userCommand: "点击发送",
                perception: samplePerception,
                optionalVisionJPEG: nil
            )
            Issue.record("Expected unsupportedProvider error for .claude")
        } catch let AIProviderError.unsupportedProvider(message) {
            #expect(message.contains("openAICompatible") || message.contains("OpenAI"))
            #expect(message.contains("cliBridge") || message.contains("CLI"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        let requests = await transport.capturedRequests
        #expect(requests.isEmpty)
    }

    @Test("ConfiguredAIProviderRouter throws missingVisionAPIKey for Gemini on vision turn when GEMINI_API_KEY is absent")
    func visionTurnMissingGeminiKeyThrowsVisionSpecificError() async {
        let config = AppConfig.default
        let transport = AIProviderMockTransport(responseJSON: "{}")
        let router = ConfiguredAIProviderRouter(
            config: config,
            environment: ["DEEPSEEK_API_KEY": "sk-ds-only"],
            transport: transport
        )

        do {
            _ = try await router.planActions(
                userCommand: "看图点击",
                perception: samplePerception,
                optionalVisionJPEG: Data([0xFF, 0xD8, 0xFF])
            )
            Issue.record("Expected missingVisionAPIKey error on vision turn without GEMINI_API_KEY")
        } catch let AIProviderError.missingVisionAPIKey(provider, envVar) {
            #expect(provider == .gemini)
            #expect(envVar == "GEMINI_API_KEY")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}
