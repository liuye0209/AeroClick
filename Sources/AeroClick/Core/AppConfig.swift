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

public struct ProviderEndpointConfig: Codable, Sendable, Equatable {
    public var baseURL: String
    public var model: String
    public var apiKeyEnv: String
    public var apiKey: String?
    public var fallbackModels: [String]?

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
    public var textAXProvider: AIProviderKind?
    public var visionProvider: AIProviderKind

    private enum CodingKeys: String, CodingKey {
        case textAXProvider, visionProvider
    }

    public init(textAXProvider: AIProviderKind? = nil, visionProvider: AIProviderKind = .gemini) {
        self.textAXProvider = textAXProvider
        self.visionProvider = visionProvider
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        textAXProvider = try container.decodeIfPresent(AIProviderKind.self, forKey: .textAXProvider)
        self.visionProvider = try container.decodeIfPresent(AIProviderKind.self, forKey: .visionProvider) ?? .gemini
    }
}

public enum SecretSource: String, Codable, Sendable, Equatable {
    case keychain
    case file
    case config
    case env
    case missing
}

public struct ResolvedSecret: Sendable, Equatable {
    public let value: String?
    public let source: SecretSource

    public var isPresent: Bool {
        value != nil
    }

    public init(value: String?, source: SecretSource) {
        self.value = value
        self.source = source
    }
}

public enum VoiceTriggerMode: String, Codable, Sendable {
    case tapToTalk, pushToTalk

    var hint: String { self == .tapToTalk ? "点按" : "按住" }
}

public struct VoiceConfig: Codable, Sendable, Equatable {
    public var silenceEndpointMs = 800
    public var sttStrategy: STTStrategy
    public var sttEndpointURL: String
    public var sttModel: String
    public var sttLiveModel: String
    public var enableLiveSTT: Bool
    public var customVocabulary: [String]?
    public var mergedVocabulary: [String] {
        let defaults = GeminiLiveSTTProvider.defaultCustomVocabulary + [
            "计算器", "书签", "飞书", "钉钉", "QQ", "日历", "提醒事项", "系统设置", "音乐", "网易云音乐",
            "Edge", "打开", "搜索", "搜一下", "查一下", "切到", "回到", "发微信", "发消息"
        ]
        var seen = Set<String>()
        return ((customVocabulary ?? []) + defaults).compactMap {
            let word = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !word.isEmpty && seen.insert(word.lowercased()).inserted ? word : nil
        }
    }

    public var sttLanguage: String
    public var sttAPIKeyEnv: String
    public var sttAPIKey: String?
    public var localWhisperEndpoint: String?
    public var triggerMode: VoiceTriggerMode
    public var pushToTalkHotkey: String
    public var allowExternalListenURL: Bool

    private enum CodingKeys: String, CodingKey {
        case silenceEndpointMs
        case sttStrategy
        case sttEndpointURL
        case sttModel
        case sttLiveModel
        case enableLiveSTT
        case customVocabulary
        case sttLanguage
        case sttAPIKeyEnv
        case sttAPIKey
        case localWhisperEndpoint
        case triggerMode
        case pushToTalkHotkey
        case allowExternalListenURL
    }

    public init(
        sttStrategy: STTStrategy,
        sttEndpointURL: String,
        sttModel: String,
        sttLiveModel: String = "gemini-transcribe-live-1",
        enableLiveSTT: Bool = false,
        sttLanguage: String = "zh",
        sttAPIKeyEnv: String,
        sttAPIKey: String? = nil,
        localWhisperEndpoint: String? = nil,
        pushToTalkHotkey: String,
        triggerMode: VoiceTriggerMode = .tapToTalk,
        allowExternalListenURL: Bool = false
    ) {
        self.sttStrategy = sttStrategy
        self.sttEndpointURL = sttEndpointURL
        self.sttModel = sttModel
        self.sttLiveModel = sttLiveModel
        self.enableLiveSTT = enableLiveSTT
        self.sttLanguage = sttLanguage
        self.sttAPIKeyEnv = sttAPIKeyEnv
        self.sttAPIKey = sttAPIKey
        self.localWhisperEndpoint = localWhisperEndpoint
        self.triggerMode = triggerMode
        self.pushToTalkHotkey = pushToTalkHotkey
        self.allowExternalListenURL = allowExternalListenURL
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        silenceEndpointMs = try container.decodeIfPresent(Int.self, forKey: .silenceEndpointMs) ?? 800
        self.sttStrategy = try container.decode(STTStrategy.self, forKey: .sttStrategy)
        self.sttEndpointURL = try container.decode(String.self, forKey: .sttEndpointURL)
        self.sttModel = try container.decode(String.self, forKey: .sttModel)
        self.sttLiveModel = try container.decodeIfPresent(String.self, forKey: .sttLiveModel) ?? "gemini-transcribe-live-1"
        self.enableLiveSTT = try container.decodeIfPresent(Bool.self, forKey: .enableLiveSTT) ?? false
        customVocabulary = try container.decodeIfPresent([String].self, forKey: .customVocabulary)
        self.sttLanguage = try container.decodeIfPresent(String.self, forKey: .sttLanguage) ?? "zh"
        self.sttAPIKeyEnv = try container.decode(String.self, forKey: .sttAPIKeyEnv)
        self.sttAPIKey = try container.decodeIfPresent(String.self, forKey: .sttAPIKey)
        self.localWhisperEndpoint = try container.decodeIfPresent(String.self, forKey: .localWhisperEndpoint)
        self.triggerMode = try container.decodeIfPresent(VoiceTriggerMode.self, forKey: .triggerMode) ?? .tapToTalk
        self.pushToTalkHotkey = try container.decode(String.self, forKey: .pushToTalkHotkey)
        self.allowExternalListenURL = try container.decodeIfPresent(Bool.self, forKey: .allowExternalListenURL) ?? false
    }

    /// Returns the trimmed ISO language code to send to cloud STT, or `nil` when `"auto"` or empty.
    public var effectiveSTTLanguage: String? {
        Self.normalizedSTTLanguage(sttLanguage)
    }

    public static func normalizedSTTLanguage(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed.caseInsensitiveCompare("auto") == .orderedSame {
            return nil
        }
        return trimmed
    }
}

struct PlannerBudget: Sendable {
    let attempt: Double
    let total: Double

    init(attempt: Double? = nil, total: Double? = nil) {
        func valid(_ value: Double?, fallback: Double) -> Double {
            guard let value, value.isFinite, value > 0 else { return fallback }
            return min(90, value)
        }
        self.total = min(14, valid(total, fallback: 14))
        self.attempt = min(self.total, 6, valid(attempt, fallback: 6))
    }
}

public struct AppConfig: Codable, Sendable, Equatable {
    public var plannerPerAttemptTimeoutSec: Double?
    public var plannerTotalTimeoutSec: Double?
    var plannerBudget: PlannerBudget {
        PlannerBudget(attempt: plannerPerAttemptTimeoutSec, total: plannerTotalTimeoutSec)
    }
    /// google, bing, baidu or a fixed HTTPS template with {query} in its path/query.
    public var searchEngine: String?
    public var effectiveSearchEngine: String { searchEngine ?? "google" }
    public var preferSecretsFile: Bool?
    public var interactionMode: ExecutionSafetyMode
    // Gemini is the single-provider mode. Keep legacy overrides intact on disk.
    public var effectiveTextProvider: AIProviderKind {
        activeProvider == .gemini ? .gemini : (routing.textAXProvider ?? activeProvider)
    }
    public var effectiveVisionProvider: AIProviderKind {
        activeProvider == .gemini ? .gemini : routing.visionProvider
    }
    public var activeProvider: AIProviderKind
    public var providers: ProvidersConfig
    public var routing: RoutingConfig
    public var voice: VoiceConfig

    public init(
        interactionMode: ExecutionSafetyMode,
        activeProvider: AIProviderKind,
        providers: ProvidersConfig,
        routing: RoutingConfig,
        voice: VoiceConfig
    ) {
        self.interactionMode = interactionMode
        self.activeProvider = activeProvider
        self.providers = providers
        self.routing = routing
        self.voice = voice
    }

    public static let `default` = AppConfig(
        interactionMode: .execute,
        activeProvider: .gemini,
        providers: ProvidersConfig(
            openAICompatible: ProviderEndpointConfig(
                baseURL: "https://api.deepseek.com/v1",
                model: "deepseek-chat",
                apiKeyEnv: "DEEPSEEK_API_KEY"
            ),
            gemini: ProviderEndpointConfig(
                baseURL: "https://generativelanguage.googleapis.com/v1beta",
                model: "gemini-helium",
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
            visionProvider: .gemini
        ),
        voice: VoiceConfig(
            sttStrategy: .cloudFirst,
            sttEndpointURL: "https://generativelanguage.googleapis.com/v1beta",
            sttModel: "gemini-transcribe-1",
            sttLanguage: "zh",
            sttAPIKeyEnv: "GEMINI_API_KEY",
            sttAPIKey: nil,
            pushToTalkHotkey: "control+option+space"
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

    public static var defaultSecretsFileURL: URL {
        defaultConfigDirectoryURL.appendingPathComponent("secrets.json", isDirectory: false)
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

    static func loadForStartup(at url: URL = defaultConfigURL) -> (config: AppConfig, loadFailed: Bool) {
        do {
            return (try loadOrCreateDefault(at: url), false)
        } catch {
            var fallback = AppConfig.default
            fallback.interactionMode = .guideOnly
            return (fallback, true)
        }
    }

    /// Loads existing user config or writes the default template on first launch.
    @discardableResult
    public static func loadOrCreateDefault(at url: URL = defaultConfigURL) throws -> AppConfig {
        if !FileManager.default.fileExists(atPath: url.path) {
            try save(.default, to: url)
            return .default
        }
        return try load(from: url)
    }

    public static func save(_ config: AppConfig, to url: URL = defaultConfigURL) throws {
        // Refuse to replace unreadable or malformed settings, even after a live edit.
        _ = try load(from: url)
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(config)
            try data.write(to: url, options: .atomic)
            invalidateSecretCache()
        } catch {
            throw AppConfigError.ioFailed(error.localizedDescription)
        }
    }

    /// Detects SwiftPM / XCTest execution so unit tests never touch real macOS Keychain.
    public static var isRunningTests: Bool {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["SWIFT_TESTING_ENABLED"] != nil
        {
            return true
        }
        let processName = ProcessInfo.processInfo.processName.lowercased()
        if processName.contains("xctest") || processName.contains("swiftpm-testing-helper") {
            return true
        }
        if ProcessInfo.processInfo.arguments.contains(where: { $0.lowercased().contains("swiftpm-testing-helper") || $0.hasSuffix(".xctest") }) {
            return true
        }
        return NSClassFromString("XCTestCase") != nil
    }

    /// Single-layer process caches so Keychain `SecItemCopyMatching` runs at most once per account per process.
    private static let processFileBackedStore = CachedSecretStore(
        base: KeychainSecretStore(),
        file: defaultSecretsFileURL
    )
    private static let processKeychainOnlyStore = CachedSecretStore(
        base: KeychainSecretStore(),
        file: nil
    )

    public static var defaultSecretStore: any SecretStore {
        secretStore(preferSecretsFile: true)
    }

    public static func secretStore(preferSecretsFile: Bool) -> any SecretStore {
        guard !isRunningTests else { return InMemorySecretStore() }
        return preferSecretsFile ? processFileBackedStore : processKeychainOnlyStore
    }

    /// Invalidates cached secrets after config updates or explicit reloads.
    public static func invalidateSecretCache(account: String? = nil) {
        if let account {
            processFileBackedStore.invalidate(account: account)
            processKeychainOnlyStore.invalidate(account: account)
        } else {
            processFileBackedStore.invalidateAll()
            processKeychainOnlyStore.invalidateAll()
        }
    }

    /// Writes a secret into the secret store (e.g., macOS Keychain) without erasing plaintext fields in config.json.
    public static func storeSecret(
        _ value: String,
        account: String,
        secretStore: any SecretStore = defaultSecretStore
    ) throws {
        try secretStore.write(value, account: account)
    }

    /// Deletes a secret from the secret store.
    public static func deleteSecret(
        account: String,
        secretStore: any SecretStore = defaultSecretStore
    ) throws {
        try secretStore.delete(account: account)
    }

    static func missingGeminiKey(stage: String) -> String {
        "Gemini \(stage) 缺少 API Key（已查钥匙串、配置、环境变量）"
    }

    /// Resolves a secret along with its source using priority: `Keychain → config.json → env`.
    /// Never returns an unresolved `$...` placeholder.
    public static func resolveSecretWithSource(
        _ rawValue: String?,
        envVar: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        secretStore: any SecretStore = defaultSecretStore
    ) -> ResolvedSecret {
        let trimmedEnvVar = nonEmpty(envVar)
        let trimmedRaw = nonEmpty(rawValue)
        let referencedVar = trimmedRaw.flatMap(extractEnvVarName(from:))

        for account in [trimmedEnvVar, referencedVar == trimmedEnvVar ? nil : referencedVar].compactMap({ $0 }) {
            if let store = secretStore as? CachedSecretStore {
                let hit = store.resolve(account)
                if hit.value != nil { return hit }
            } else if let value = nonEmpty(secretStore.read(account: account)) {
                return ResolvedSecret(value: value, source: .keychain)
            }
        }

        // 2. config.json direct value (or explicit $VAR reference into env).
        if let raw = trimmedRaw {
            if let refVar = referencedVar {
                if let resolved = nonEmpty(environment[refVar]) {
                    return ResolvedSecret(value: resolved, source: .env)
                }
                return ResolvedSecret(value: nil, source: .missing)
            }
            return ResolvedSecret(value: raw, source: .config)
        }

        // 3. Process environment variable fallback.
        if let account = trimmedEnvVar, let resolved = nonEmpty(environment[account]) {
            return ResolvedSecret(value: resolved, source: .env)
        }

        return ResolvedSecret(value: nil, source: .missing)
    }

    /// Resolves a secret from Keychain, an optional direct value (supporting `$ENV_VAR` / `${ENV_VAR}`),
    /// or a fallback environment variable name. Never returns an unresolved `$...` placeholder.
    public static func resolveSecret(
        _ rawValue: String?,
        envVar: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        secretStore: any SecretStore = defaultSecretStore
    ) -> String? {
        resolveSecretWithSource(
            rawValue,
            envVar: envVar,
            environment: environment,
            secretStore: secretStore
        ).value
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
