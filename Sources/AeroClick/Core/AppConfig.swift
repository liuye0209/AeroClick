import Foundation

public enum AIProviderKind: String, Codable, Sendable, Equatable {
    case openAICompatible
    case gemini
    case claude
    case cliBridge
}

public enum STTStrategy: String, Codable, Sendable, Equatable {
    case cloudFirst
    case appleNative
}

public enum TTSProviderKind: String, Codable, Sendable, Equatable {
    case systemAVSpeech
    case fishAudio
    case cosyVoice
    case edgeTTS
}

public struct ProviderEndpointConfig: Codable, Sendable, Equatable {
    public var baseURL: String
    public var model: String
    public var apiKeyEnv: String
    public var apiKey: String?

    public init(baseURL: String, model: String, apiKeyEnv: String, apiKey: String? = nil) {
        self.baseURL = baseURL
        self.model = model
        self.apiKeyEnv = apiKeyEnv
        self.apiKey = apiKey
    }
}

public struct CLIBridgeConfig: Codable, Sendable, Equatable {
    public var executablePath: String
    public var arguments: [String]
    public var timeoutSeconds: Int

    public init(executablePath: String, arguments: [String], timeoutSeconds: Int = 45) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct ProvidersConfig: Codable, Sendable, Equatable {
    public var openAICompatible: ProviderEndpointConfig
    public var gemini: ProviderEndpointConfig
    public var claude: ProviderEndpointConfig
    public var cliBridge: CLIBridgeConfig

    public init(
        openAICompatible: ProviderEndpointConfig,
        gemini: ProviderEndpointConfig,
        claude: ProviderEndpointConfig,
        cliBridge: CLIBridgeConfig
    ) {
        self.openAICompatible = openAICompatible
        self.gemini = gemini
        self.claude = claude
        self.cliBridge = cliBridge
    }
}

public struct RoutingConfig: Codable, Sendable, Equatable {
    public var textAXProvider: AIProviderKind
    public var visionProvider: AIProviderKind
    public var complexTaskProvider: AIProviderKind

    public init(
        textAXProvider: AIProviderKind,
        visionProvider: AIProviderKind,
        complexTaskProvider: AIProviderKind
    ) {
        self.textAXProvider = textAXProvider
        self.visionProvider = visionProvider
        self.complexTaskProvider = complexTaskProvider
    }
}

public struct VoiceConfig: Codable, Sendable, Equatable {
    public var sttStrategy: STTStrategy
    public var sttEndpointURL: String
    public var sttModel: String
    public var sttAPIKeyEnv: String
    public var pushToTalkHotkey: String
    public var wakeWordEnabled: Bool
    public var vadSilenceMilliseconds: Int

    public init(
        sttStrategy: STTStrategy,
        sttEndpointURL: String,
        sttModel: String,
        sttAPIKeyEnv: String,
        pushToTalkHotkey: String,
        wakeWordEnabled: Bool,
        vadSilenceMilliseconds: Int
    ) {
        self.sttStrategy = sttStrategy
        self.sttEndpointURL = sttEndpointURL
        self.sttModel = sttModel
        self.sttAPIKeyEnv = sttAPIKeyEnv
        self.pushToTalkHotkey = pushToTalkHotkey
        self.wakeWordEnabled = wakeWordEnabled
        self.vadSilenceMilliseconds = vadSilenceMilliseconds
    }
}

public struct TTSConfig: Codable, Sendable, Equatable {
    public var provider: TTSProviderKind
    public var endpointURL: String
    public var voiceID: String
    public var apiKeyEnv: String

    public init(provider: TTSProviderKind, endpointURL: String, voiceID: String, apiKeyEnv: String) {
        self.provider = provider
        self.endpointURL = endpointURL
        self.voiceID = voiceID
        self.apiKeyEnv = apiKeyEnv
    }
}

public struct AppConfig: Codable, Sendable, Equatable {
    public var interactionMode: ExecutionSafetyMode
    public var activeProvider: AIProviderKind
    public var providers: ProvidersConfig
    public var routing: RoutingConfig
    public var voice: VoiceConfig
    public var tts: TTSConfig

    public init(
        interactionMode: ExecutionSafetyMode,
        activeProvider: AIProviderKind,
        providers: ProvidersConfig,
        routing: RoutingConfig,
        voice: VoiceConfig,
        tts: TTSConfig
    ) {
        self.interactionMode = interactionMode
        self.activeProvider = activeProvider
        self.providers = providers
        self.routing = routing
        self.voice = voice
        self.tts = tts
    }

    public static let `default` = AppConfig(
        interactionMode: .guideOnly,
        activeProvider: .gemini,
        providers: ProvidersConfig(
            openAICompatible: ProviderEndpointConfig(
                baseURL: "https://api.deepseek.com/v1",
                model: "deepseek-chat",
                apiKeyEnv: "OPENAI_API_KEY"
            ),
            gemini: ProviderEndpointConfig(
                baseURL: "https://generativelanguage.googleapis.com/v1beta",
                model: "gemini-2.5-flash",
                apiKeyEnv: "GEMINI_API_KEY"
            ),
            claude: ProviderEndpointConfig(
                baseURL: "https://api.anthropic.com/v1",
                model: "claude-sonnet-4-20250514",
                apiKeyEnv: "ANTHROPIC_API_KEY"
            ),
            cliBridge: CLIBridgeConfig(
                executablePath: "/usr/bin/env",
                arguments: ["gemini", "-p"],
                timeoutSeconds: 45
            )
        ),
        routing: RoutingConfig(
            textAXProvider: .openAICompatible,
            visionProvider: .gemini,
            complexTaskProvider: .cliBridge
        ),
        voice: VoiceConfig(
            sttStrategy: .cloudFirst,
            sttEndpointURL: "https://api.groq.com/openai/v1/audio/transcriptions",
            sttModel: "whisper-large-v3-turbo",
            sttAPIKeyEnv: "GROQ_API_KEY",
            pushToTalkHotkey: "rightOption",
            wakeWordEnabled: false,
            vadSilenceMilliseconds: 900
        ),
        tts: TTSConfig(
            provider: .systemAVSpeech,
            endpointURL: "https://api.fish.audio/v1/tts",
            voiceID: "",
            apiKeyEnv: "FISH_AUDIO_API_KEY"
        )
    )
}

public enum AppConfigError: Error, Sendable, Equatable {
    case decodingFailed(String)
    case ioFailed(String)
}

public enum AppConfigStore: Sendable {
    public static var defaultConfigDirectoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("aeroclick", isDirectory: true)
    }

    public static var defaultConfigURL: URL {
        defaultConfigDirectoryURL.appendingPathComponent("config.json", isDirectory: false)
    }

    public static func load(from url: URL = defaultConfigURL) throws -> AppConfig {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .default
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw AppConfigError.ioFailed(error.localizedDescription)
        }
        do {
            return try JSONDecoder().decode(AppConfig.self, from: data)
        } catch {
            throw AppConfigError.decodingFailed(error.localizedDescription)
        }
    }

    public static func save(_ config: AppConfig, to url: URL = defaultConfigURL) throws {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(config)
            try data.write(to: url, options: .atomic)
        } catch {
            throw AppConfigError.ioFailed(error.localizedDescription)
        }
    }

    /// Resolves a secret from an optional direct value (supporting `$ENV_VAR` or `${ENV_VAR}` syntax)
    /// or a fallback environment variable name. Never returns an unresolved `$...` placeholder.
    public static func resolveSecret(
        _ rawValue: String?,
        envVar: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let raw = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            if let referencedVar = extractEnvVarName(from: raw) {
                return nonEmpty(environment[referencedVar])
            }
            return raw
        }
        if let envVar = envVar?.trimmingCharacters(in: .whitespacesAndNewlines), !envVar.isEmpty {
            return nonEmpty(environment[envVar])
        }
        return nil
    }

    private static func extractEnvVarName(from token: String) -> String? {
        if token.hasPrefix("${"), token.hasSuffix("}"), token.count > 3 {
            return String(token.dropFirst(2).dropLast(1))
        }
        if token.hasPrefix("$"), token.count > 1 {
            return String(token.dropFirst(1))
        }
        return nil
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
