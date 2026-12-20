import Foundation

public enum AIProviderError: Error, Sendable, Equatable {
    case missingAPIKey(String)
    case missingVisionAPIKey(provider: AIProviderKind, envVar: String)
    case unsupportedProvider(String)
    case invalidEndpoint(String)
    case httpError(statusCode: Int, message: String)
    case emptyResponse
    case invalidActionJSON(String)
    case cliProcessFailed(String)
    case cliTimedOut
}

/// Byte-stable static system prompt pinned at prefix for optimal prompt caching.
/// Strictly forbids any conversational reply, greeting, or explanation — pure JSON action array ONLY.
public enum PureActionSystemPrompt: Sendable {
    public static let staticPrompt: String = """
    AeroClick macOS UI action compiler.
    Output ONLY a compact minified JSON array of actions (no prose/markdown/whitespace).
    Rules: use SoM element id for clickElement (never pixel coords); prefer openApp/openURL/shortcut(find); emit look only if SoM lacks visual info; set highRisk:true for delete/quit/payment/transfer. If no action, output [].
    Actions:
    {"action":"openApp","target":"WeChat"}
    {"action":"openURL","url":"https://example.com"}
    {"action":"clickElement","id":1,"button":"left","highRisk":false}
    {"action":"shortcut","name":"find|spotlight|commandPalette|quickOpen|focusAddressBar|newTab|copy|paste|selectAll|undo|escape","query":"...","submit":true}
    {"action":"typeText","text":"...","highRisk":false}
    {"action":"hotkey","key":"return","modifiers":["command"],"highRisk":false}
    {"action":"scrollUntilText","query":"...","direction":"down|up|left|right","maxSteps":5}
    {"action":"look","roi":{"x":0,"y":0,"width":1000,"height":1000}}
    {"action":"wait","milliseconds":200}
    """

    public static func buildUserMessage(userCommand: String, perception: CompiledPerception) -> String {
        let titleSegment = perception.windowTitle.map { " | Window: \($0)" } ?? ""
        let uiSection = perception.manifest.isEmpty ? "(empty)" : perception.manifest
        return """
        App: \(perception.appName)\(titleSegment)
        UI:
        \(uiSection)
        Cmd: \(userCommand)
        """
    }
}

/// Strict parser converting pure-action JSON arrays (with optional markdown code fence stripping)
/// into strongly-typed `[AssistantAction]`. Rejects conversational prose and unknown action types.
public enum PureActionJSONParser: Sendable {
    private struct WireROI: Decodable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    private struct WireAction: Decodable {
        let action: String
        let target: String?
        let name: String?
        let nameOrBundleId: String?
        let url: String?
        let id: Int?
        let button: String?
        let highRisk: Bool?
        let query: String?
        let submit: Bool?
        let text: String?
        let key: String?
        let modifiers: [String]?
        let direction: String?
        let maxSteps: Int?
        let settleMilliseconds: Int?
        let milliseconds: Int?
        let roi: WireROI?
    }

    private struct ActionsEnvelope: Decodable {
        let actions: [WireAction]
    }

    public static func parse(_ rawOutput: String) throws -> [AssistantAction] {
        let cleaned = stripMarkdownFences(from: rawOutput)
        guard !cleaned.isEmpty else {
            throw AIProviderError.invalidActionJSON("Empty model output")
        }

        let data = Data(cleaned.utf8)
        let decoder = JSONDecoder()

        let wireActions: [WireAction]
        if let direct = try? decoder.decode([WireAction].self, from: data) {
            wireActions = direct
        } else if let wrapped = try? decoder.decode(ActionsEnvelope.self, from: data) {
            wireActions = wrapped.actions
        } else {
            throw AIProviderError.invalidActionJSON("Expected pure JSON action array")
        }

        return try wireActions.map(convert)
    }

    private static func stripMarkdownFences(from raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            if let firstNewline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNewline)...])
            }
            if text.hasSuffix("```") {
                text = String(text.dropLast(3))
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    private static func convert(_ item: WireAction) throws -> AssistantAction {
        let kind = item.action.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case "openApp":
            guard let target = (item.target ?? item.nameOrBundleId ?? item.name)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !target.isEmpty
            else {
                throw AIProviderError.invalidActionJSON("openApp missing target")
            }
            return .openApp(nameOrBundleId: target)

        case "openURL":
            guard let url = item.url?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty else {
                throw AIProviderError.invalidActionJSON("openURL missing url")
            }
            return .openURL(url: url)

        case "clickElement":
            guard let id = item.id else {
                throw AIProviderError.invalidActionJSON("clickElement missing id")
            }
            let button = item.button.flatMap(MouseButton.init(rawValue:)) ?? .left
            return .clickElement(id: id, button: button, highRisk: item.highRisk ?? false)

        case "shortcut":
            guard let rawName = item.name, let shortcut = SystemShortcut(rawValue: rawName) else {
                throw AIProviderError.invalidActionJSON("shortcut missing or unsupported name")
            }
            return .shortcut(
                shortcut,
                query: item.query,
                submit: item.submit ?? false,
                highRisk: item.highRisk ?? false
            )

        case "typeText":
            guard let text = item.text else {
                throw AIProviderError.invalidActionJSON("typeText missing text")
            }
            return .typeText(text, highRisk: item.highRisk ?? false)

        case "hotkey":
            guard let key = item.key?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
                throw AIProviderError.invalidActionJSON("hotkey missing key")
            }
            let mods = (item.modifiers ?? []).compactMap { KeyModifier(rawValue: $0.lowercased()) }
            return .hotkey(key: key, modifiers: mods, highRisk: item.highRisk ?? false)

        case "scrollUntilText":
            guard let query = item.query?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
                throw AIProviderError.invalidActionJSON("scrollUntilText missing query")
            }
            let direction = item.direction.flatMap(ScrollDirection.init(rawValue:)) ?? .down
            return .scrollUntilText(
                query: query,
                direction: direction,
                at: nil,
                maxSteps: item.maxSteps ?? 5,
                settleMilliseconds: item.settleMilliseconds ?? 220
            )

        case "look":
            let normalizedROI: NormalizedRect? = item.roi.map { roi in
                NormalizedRect(x: roi.x, y: roi.y, width: roi.width, height: roi.height).clamped()
            }
            return .look(roi: normalizedROI)

        case "wait":
            return .wait(milliseconds: max(0, item.milliseconds ?? 200))

        default:
            throw AIProviderError.invalidActionJSON("Unsupported action: \(kind)")
        }
    }
}

// MARK: - OpenAI-Compatible Provider (DeepSeek / OpenAI / Relays)

public struct OpenAICompatibleProvider: PureActionLLMProvider {
    private let config: ProviderEndpointConfig
    private let apiKey: String
    private let transport: any HTTPDataTransport

    public init(
        config: ProviderEndpointConfig,
        apiKey: String,
        transport: any HTTPDataTransport = URLSessionHTTPTransport(timeoutInterval: 30)
    ) {
        self.config = config
        self.apiKey = apiKey
        self.transport = transport
    }

    public func planActions(
        userCommand: String,
        perception: CompiledPerception,
        optionalVisionJPEG: Data?
    ) async throws -> [AssistantAction] {
        let start = ContinuousClock.now
        TurnLatency.current?.set("plannerModel", config.model)
        defer { TurnLatency.current?.record("llmMs", since: start) }
        let base = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(base)/chat/completions") else {
            throw AIProviderError.invalidEndpoint(config.baseURL)
        }

        let userText = PureActionSystemPrompt.buildUserMessage(userCommand: userCommand, perception: perception)
        let userContent: Any
        if let jpeg = optionalVisionJPEG, !jpeg.isEmpty {
            let b64 = jpeg.base64EncodedString()
            userContent = [
                ["type": "text", "text": userText],
                ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(b64)"]],
            ]
        } else {
            userContent = userText
        }

        let payload: [String: Any] = [
            "model": config.model,
            "temperature": 0,
            "messages": [
                ["role": "system", "content": PureActionSystemPrompt.staticPrompt],
                ["role": "user", "content": userContent],
            ],
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: payload,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )

        let (data, response) = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else {
            let msg = String(data: data.prefix(240), encoding: .utf8) ?? ""
            throw AIProviderError.httpError(statusCode: response.statusCode, message: msg)
        }

        struct ChatCompletionResponse: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable {
                    let content: String?
                }
                let message: Message
            }
            let choices: [Choice]
        }

        let decoded = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        guard let rawContent = decoded.choices.first?.message.content else {
            throw AIProviderError.emptyResponse
        }
        return try PureActionJSONParser.parse(rawContent)
    }
}

// MARK: - Gemini Provider

public struct GeminiProvider: PureActionLLMProvider {
    private let config: ProviderEndpointConfig
    private let apiKey: String
    private let transport: any HTTPDataTransport

    public init(
        config: ProviderEndpointConfig,
        apiKey: String,
        transport: any HTTPDataTransport = URLSessionHTTPTransport(timeoutInterval: 30)
    ) {
        self.config = config
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.transport = transport
    }

    /// Builds a model-safe Gemini `generationConfig` enforcing low-latency thinking guardrails:
    /// - `gemini-4-*` and `gemini-3.8-*`: explicitly sets `thinkingConfig.thinkingLevel = "LOW"`
    ///   (never defaults to `HIGH`, never passes `MINIMAL` or deprecated `thinkingBudget`).
    /// - `gemini-4-*`: omits ignored sampling fields (`temperature`/`topP`/`topK`).
    /// - Always preserves `maxOutputTokens = 2048` headroom for thinking + compact JSON output,
    ///   and strictly avoids unsupported fields (`frequencyPenalty`, `presencePenalty`, `candidateCount`).
    public static func buildGenerationConfig(forModel rawModel: String) -> [String: Any] {
        let model = rawModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isGemini4 = model.hasPrefix("gemini-4-") || model == "gemini-4"
        let isGemini38 = model.hasPrefix("gemini-3.8-") || model == "gemini-3.8"

        var generationConfig: [String: Any] = [
            "maxOutputTokens": 2048,
            "responseMimeType": "application/json",
        ]

        if isGemini4 || isGemini38 {
            generationConfig["thinkingConfig"] = [
                "thinkingLevel": "LOW",
            ]
        }

        if !isGemini4 {
            generationConfig["temperature"] = 0
        }

        return generationConfig
    }

    public func planActions(
        userCommand: String,
        perception: CompiledPerception,
        optionalVisionJPEG: Data?
    ) async throws -> [AssistantAction] {
        let start = ContinuousClock.now
        TurnLatency.current?.set("plannerModel", config.model)
        defer { TurnLatency.current?.record("llmMs", since: start) }
        let base = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let model = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty,
              let url = URL(string: "\(base)/models/\(model):generateContent")
        else {
            throw AIProviderError.invalidEndpoint(config.baseURL)
        }

        let userText = PureActionSystemPrompt.buildUserMessage(userCommand: userCommand, perception: perception)
        var parts: [[String: Any]] = [["text": userText]]
        if let jpeg = optionalVisionJPEG, !jpeg.isEmpty {
            parts.append([
                "inlineData": [
                    "mimeType": "image/jpeg",
                    "data": jpeg.base64EncodedString(),
                ],
            ])
        }

        let payload: [String: Any] = [
            "systemInstruction": [
                "parts": [["text": PureActionSystemPrompt.staticPrompt]],
            ],
            "contents": [
                ["role": "user", "parts": parts],
            ],
            "generationConfig": Self.buildGenerationConfig(forModel: model),
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: payload,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )

        let (data, response) = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else {
            let rawMsg = String(data: data.prefix(240), encoding: .utf8) ?? ""
            let safeMsg = DiagnosticReportRedactor.redact(rawMsg)
            throw AIProviderError.httpError(statusCode: response.statusCode, message: safeMsg)
        }

        struct GeminiResponse: Decodable {
            struct Candidate: Decodable {
                struct Content: Decodable {
                    struct Part: Decodable {
                        let text: String?
                        let thought: Bool?
                    }
                    let parts: [Part]?
                }
                let content: Content?
            }
            let candidates: [Candidate]?
        }

        let decoded = try JSONDecoder().decode(GeminiResponse.self, from: data)
        let text = decoded.candidates?
            .first?
            .content?
            .parts?
            .filter { $0.thought != true }
            .compactMap(\.text)
            .joined(separator: "\n")

        guard let text, !text.isEmpty else {
            throw AIProviderError.emptyResponse
        }
        return try PureActionJSONParser.parse(text)
    }
}

// MARK: - Local CLI Bridge Provider

public struct CLIBridgeProvider: PureActionLLMProvider {
    private final class ProcessBox: @unchecked Sendable {
        let process: Process
        init(_ process: Process) { self.process = process }
    }

    private let config: CLIBridgeConfig

    public var isSlowBrain: Bool { true }

    public init(config: CLIBridgeConfig) {
        self.config = config
    }

    public func planActions(
        userCommand: String,
        perception: CompiledPerception,
        optionalVisionJPEG: Data?
    ) async throws -> [AssistantAction] {
        let start = ContinuousClock.now
        TurnLatency.current?.set("plannerModel", "cliBridge")
        defer { TurnLatency.current?.record("llmMs", since: start) }
        let prompt = """
        \(PureActionSystemPrompt.staticPrompt)

        \(PureActionSystemPrompt.buildUserMessage(userCommand: userCommand, perception: perception))
        """

        let executable = config.executablePath
        let baseArgs = config.arguments
        let timeoutSec = max(1, config.timeoutSeconds)
        let box = ProcessBox(Process())

        let rawOutput = try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                try Self.runProcess(
                    process: box.process,
                    executablePath: executable,
                    arguments: baseArgs,
                    prompt: prompt,
                    timeoutSeconds: timeoutSec
                )
            }.value
        } onCancel: {
            if box.process.isRunning {
                box.process.terminate()
            }
        }

        try Task.checkCancellation()
        return try PureActionJSONParser.parse(rawOutput)
    }

    private static func runProcess(
        process: Process,
        executablePath: String,
        arguments: [String],
        prompt: String,
        timeoutSeconds: Int
    ) throws -> String {
        process.executableURL = URL(fileURLWithPath: executablePath)
        // If invoking `sh -c <script>`, pass prompt on stdin rather than appending an extra arg.
        if arguments.contains("-c") {
            process.arguments = arguments
        } else {
            process.arguments = arguments + [prompt]
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let stdinPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = stdinPipe

        let doneSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            doneSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            throw AIProviderError.cliProcessFailed(error.localizedDescription)
        }

        if arguments.contains("-c") {
            stdinPipe.fileHandleForWriting.write(Data(prompt.utf8))
        }
        try? stdinPipe.fileHandleForWriting.close()

        let waitResult = doneSemaphore.wait(timeout: .now() + .seconds(timeoutSeconds))
        if waitResult == .timedOut {
            process.terminate()
            throw AIProviderError.cliTimedOut
        }

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()

        guard process.terminationStatus == 0 else {
            let errText = String(data: errData, encoding: .utf8) ?? "exit \(process.terminationStatus)"
            throw AIProviderError.cliProcessFailed(errText)
        }

        let output = String(data: outData, encoding: .utf8) ?? ""
        guard !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIProviderError.emptyResponse
        }
        return output
    }
}

// MARK: - Config-Driven Router

public struct ConfiguredAIProviderRouter: PureActionLLMProvider {
    private let config: AppConfig
    private let environment: [String: String]
    private let secretStore: any SecretStore
    private let transport: any HTTPDataTransport

    public var isSlowBrain: Bool {
        config.activeProvider == .cliBridge
    }

    public init(
        config: AppConfig,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        secretStore: any SecretStore = AppConfigStore.defaultSecretStore,
        transport: any HTTPDataTransport = URLSessionHTTPTransport(timeoutInterval: 30)
    ) {
        self.config = config
        self.environment = environment
        self.secretStore = secretStore
        self.transport = transport
    }

    public func planActions(
        userCommand: String,
        perception: CompiledPerception,
        optionalVisionJPEG: Data?
    ) async throws -> [AssistantAction] {
        let isVisionTurn = (optionalVisionJPEG != nil)
        let selectedKind: AIProviderKind = isVisionTurn
            ? config.routing.visionProvider
            : config.activeProvider
        let provider = try makeProvider(for: selectedKind, isVisionTurn: isVisionTurn)
        return try await provider.planActions(
            userCommand: userCommand,
            perception: perception,
            optionalVisionJPEG: optionalVisionJPEG
        )
    }

    private func makeProvider(for kind: AIProviderKind, isVisionTurn: Bool) throws -> any PureActionLLMProvider {
        switch kind {
        case .openAICompatible:
            let endpoint = config.providers.openAICompatible
            guard let key = AppConfigStore.resolveSecret(
                endpoint.apiKey,
                envVar: endpoint.apiKeyEnv,
                environment: environment,
                secretStore: secretStore
            ) else {
                if isVisionTurn {
                    throw AIProviderError.missingVisionAPIKey(provider: .openAICompatible, envVar: endpoint.apiKeyEnv)
                }
                throw AIProviderError.missingAPIKey(endpoint.apiKeyEnv)
            }
            return OpenAICompatibleProvider(config: endpoint, apiKey: key, transport: transport)

        case .claude:
            throw AIProviderError.unsupportedProvider(
                "Claude 原生协议暂未实现，请改用 openAICompatible 中转或 cliBridge"
            )

        case .gemini:
            let endpoint = config.providers.gemini
            guard let key = AppConfigStore.resolveSecret(
                endpoint.apiKey,
                envVar: endpoint.apiKeyEnv,
                environment: environment,
                secretStore: secretStore
            ) else {
                if isVisionTurn {
                    throw AIProviderError.missingVisionAPIKey(provider: .gemini, envVar: endpoint.apiKeyEnv)
                }
                throw AIProviderError.missingAPIKey(endpoint.apiKeyEnv)
            }
            return GeminiProvider(config: endpoint, apiKey: key, transport: transport)

        case .cliBridge:
            return CLIBridgeProvider(config: config.providers.cliBridge)
        }
    }
}
