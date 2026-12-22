import Foundation
import Testing
@testable import AeroClick

@Suite("AppConfig")
struct AppConfigTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aeroclick-config-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Startup creates defaults only when missing and protects invalid configurations")
    func startupProtectsBrokenConfig() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.json")
        let initial = AppConfigStore.loadForStartup(at: url)
        #expect(!initial.loadFailed)
        #expect(initial.config.interactionMode == .execute)
        #expect(FileManager.default.fileExists(atPath: url.path))

        for contents in ["{", "{}"] {
            let original = Data(contents.utf8)
            try original.write(to: url)
            let startup = AppConfigStore.loadForStartup(at: url)
            #expect(startup.loadFailed)
            #expect(startup.config.interactionMode == .guideOnly)
            #expect(throws: AppConfigError.self) {
                try AppConfigStore.save(.default, to: url)
            }
            #expect(try Data(contentsOf: url) == original)
        }
    }

    @Test("Default config URL targets ~/.config/aeroclick/config.json")
    func defaultConfigURLUsesAeroClickPath() {
        let path = AppConfigStore.defaultConfigURL.path
        #expect(path.hasSuffix("/.config/aeroclick/config.json"))
    }

    @Test("Loading missing file returns default silent direct-control config with execute mode")
    func loadMissingFileReturnsDefaultConfig() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let missingURL = dir.appendingPathComponent("config.json")
        let config = try AppConfigStore.load(from: missingURL)

        #expect(config == AppConfig.default)
        #expect(config.interactionMode == .execute)
        #expect(config.voice.sttStrategy == .cloudFirst)
        #expect(config.voice.pushToTalkHotkey == "control+option+space")
    }

    @Test("loadOrCreateDefault auto-generates config.json template on first launch without overwriting existing file")
    func loadOrCreateDefaultGeneratesTemplateOnce() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let configURL = dir.appendingPathComponent("config.json")
        #expect(!FileManager.default.fileExists(atPath: configURL.path))

        let created = try AppConfigStore.loadOrCreateDefault(at: configURL)
        #expect(FileManager.default.fileExists(atPath: configURL.path))
        #expect(created == AppConfig.default)

        var customized = created
        customized.activeProvider = .openAICompatible
        try AppConfigStore.save(customized, to: configURL)

        let reloaded = try AppConfigStore.loadOrCreateDefault(at: configURL)
        #expect(reloaded.activeProvider == .openAICompatible)
    }

    @Test("Saving and reloading preserves all fields and tolerates legacy authorizedExecute value")
    func saveAndReloadRoundTripAndLegacyModeDecode() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("nested/config.json")
        var config = AppConfig.default
        config.interactionMode = .guideOnly
        config.activeProvider = .gemini
        config.voice.pushToTalkHotkey = "command+shift+space"

        try AppConfigStore.save(config, to: fileURL)
        let loaded = try AppConfigStore.load(from: fileURL)
        #expect(loaded == config)

        let legacyMode = try JSONDecoder().decode(ExecutionSafetyMode.self, from: Data("\"authorizedExecute\"".utf8))
        #expect(legacyMode == .execute)
    }

    @Test("Corrupted JSON throws AppConfigError.decodingFailed")
    func malformedJSONThrowsDecodingError() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let badURL = dir.appendingPathComponent("bad.json")
        try Data("{ invalid json".utf8).write(to: badURL)

        #expect(throws: AppConfigError.self) {
            _ = try AppConfigStore.load(from: badURL)
        }
    }

    @Test("Secret resolution supports envVar, $VAR, ${VAR}, and never leaks unset placeholders")
    func resolveSecretFromEnvAndPlaceholders() {
        let env = [
            "GEMINI_API_KEY": "gm-secret-123",
            "GROQ_API_KEY": "gsk-secret-456",
            "EMPTY_KEY": "   ",
        ]

        #expect(AppConfigStore.resolveSecret(nil, envVar: "GEMINI_API_KEY", environment: env) == "gm-secret-123")
        #expect(AppConfigStore.resolveSecret("$GROQ_API_KEY", envVar: nil, environment: env) == "gsk-secret-456")
        #expect(AppConfigStore.resolveSecret("${GEMINI_API_KEY}", envVar: nil, environment: env) == "gm-secret-123")
        #expect(AppConfigStore.resolveSecret("$UNSET_API_KEY", envVar: nil, environment: env) == nil)
        #expect(AppConfigStore.resolveSecret(nil, envVar: "EMPTY_KEY", environment: env) == nil)
        #expect(AppConfigStore.resolveSecret("direct-token", envVar: nil, environment: env) == "direct-token")
    }

    @Test("VoiceConfig defaults sttLanguage to zh, tolerates legacy JSON without sttLanguage, and normalizes auto/empty")
    func voiceConfigSTTLanguageDefaultsAndLegacyDecode() throws {
        #expect(AppConfig.default.voice.sttLanguage == "zh")
        #expect(AppConfig.default.voice.effectiveSTTLanguage == "zh")

        var autoVoice = AppConfig.default.voice
        autoVoice.sttLanguage = "AUTO"
        #expect(autoVoice.effectiveSTTLanguage == nil)

        autoVoice.sttLanguage = "   "
        #expect(autoVoice.effectiveSTTLanguage == nil)

        autoVoice.sttLanguage = " en "
        #expect(autoVoice.effectiveSTTLanguage == "en")

        // Legacy config.json without sttLanguage field must decode with default "zh"
        let legacyVoiceJSON = """
        {
          "sttStrategy": "cloudFirst",
          "sttEndpointURL": "https://api.groq.com/openai/v1/audio/transcriptions",
          "sttModel": "whisper-large-v3-turbo",
          "sttAPIKeyEnv": "GROQ_API_KEY",
          "pushToTalkHotkey": "control+option+space"
        }
        """
        let decoded = try JSONDecoder().decode(VoiceConfig.self, from: Data(legacyVoiceJSON.utf8))
        #expect(decoded.sttLanguage == "zh")
        #expect(decoded.allowExternalListenURL == false)
        #expect(AppConfig.default.voice.allowExternalListenURL == false)
    }

    @Test("resolveSecretWithSource classifies config, env, and missing accurately without leaking values")
    func resolveSecretWithSourceClassification() {
        let env = ["GROQ_API_KEY": "gsk-env-token"]

        let fromConfig = AppConfigStore.resolveSecretWithSource("gsk-direct", envVar: "GROQ_API_KEY", environment: env)
        #expect(fromConfig == ResolvedSecret(value: "gsk-direct", source: .config))

        let fromEnvRef = AppConfigStore.resolveSecretWithSource("$GROQ_API_KEY", envVar: nil, environment: env)
        #expect(fromEnvRef == ResolvedSecret(value: "gsk-env-token", source: .env))

        let fromEnvFallback = AppConfigStore.resolveSecretWithSource(nil, envVar: "GROQ_API_KEY", environment: env)
        #expect(fromEnvFallback == ResolvedSecret(value: "gsk-env-token", source: .env))

        let missing = AppConfigStore.resolveSecretWithSource("$UNSET", envVar: "MISSING_KEY", environment: env)
        #expect(missing == ResolvedSecret(value: nil, source: .missing))
        #expect(missing.isPresent == false)
    }

    @Test("Default OpenAI-compatible apiKeyEnv is DEEPSEEK_API_KEY and legacy config.json with explicit text routing decodes cleanly")
    func defaultDeepSeekEnvAndLegacyRoutingDecode() throws {
        #expect(AppConfig.default.providers.openAICompatible.apiKeyEnv == "DEEPSEEK_API_KEY")

        // Legacy config.json containing textAXProvider and legacy complexTaskProvider and custom apiKeyEnv
        let legacyJSON = """
        {
          "interactionMode": "execute",
          "activeProvider": "openAICompatible",
          "providers": {
            "openAICompatible": {
              "baseURL": "https://api.deepseek.com/v1",
              "model": "deepseek-chat",
              "apiKeyEnv": "CUSTOM_OPENAI_KEY"
            },
            "gemini": {
              "baseURL": "https://generativelanguage.googleapis.com/v1beta",
              "model": "gemini-2.5-flash",
              "apiKeyEnv": "GEMINI_API_KEY"
            },
            "claude": {
              "baseURL": "https://api.anthropic.com/v1",
              "model": "claude-sonnet-4-20250514",
              "apiKeyEnv": "ANTHROPIC_API_KEY"
            },
            "cliBridge": {
              "executablePath": "/usr/bin/env",
              "arguments": ["gemini", "-p"],
              "timeoutSeconds": 45
            }
          },
          "routing": {
            "textAXProvider": "openAICompatible",
            "visionProvider": "gemini",
            "complexTaskProvider": "cliBridge"
          },
          "voice": {
            "sttStrategy": "cloudFirst",
            "sttEndpointURL": "https://api.groq.com/openai/v1/audio/transcriptions",
            "sttModel": "whisper-large-v3-turbo",
            "sttLanguage": "zh",
            "sttAPIKeyEnv": "GROQ_API_KEY",
            "pushToTalkHotkey": "control+option+space"
          }
        }
        """

        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(legacyJSON.utf8))
        #expect(decoded.providers.openAICompatible.apiKeyEnv == "CUSTOM_OPENAI_KEY")
        #expect(decoded.routing.visionProvider == .gemini)
        #expect(decoded.effectiveTextProvider == .openAICompatible)
    }

    @Test("resolveSecretWithSource follows Keychain -> config.json -> env priority with trim and accurate SecretSource")
    func secretStoreThreeTierPriorityAndTrimming() throws {
        #expect(AppConfigStore.isRunningTests == true)

        let store = InMemorySecretStore(["GROQ_API_KEY": "  kc-groq-secret  "])
        let env = ["GROQ_API_KEY": "  env-groq-secret  "]

        // 1. Keychain wins over config.json and env
        let fromKeychain = AppConfigStore.resolveSecretWithSource(
            "cfg-groq-secret",
            envVar: "GROQ_API_KEY",
            environment: env,
            secretStore: store
        )
        #expect(fromKeychain == ResolvedSecret(value: "kc-groq-secret", source: .keychain))

        // 2. Whitespace-only Keychain falls back to trimmed config.json
        let whitespaceStore = InMemorySecretStore(["GROQ_API_KEY": "   \n\t  "])
        let fromConfig = AppConfigStore.resolveSecretWithSource(
            "  cfg-groq-secret  ",
            envVar: "GROQ_API_KEY",
            environment: env,
            secretStore: whitespaceStore
        )
        #expect(fromConfig == ResolvedSecret(value: "cfg-groq-secret", source: .config))

        // 3. Empty Keychain + whitespace config falls back to trimmed env
        try store.delete(account: "GROQ_API_KEY")
        let fromEnv = AppConfigStore.resolveSecretWithSource(
            "   ",
            envVar: "GROQ_API_KEY",
            environment: env,
            secretStore: store
        )
        #expect(fromEnv == ResolvedSecret(value: "env-groq-secret", source: .env))

        // 4. All empty/whitespace -> missing
        let missing = AppConfigStore.resolveSecretWithSource(
            "  ",
            envVar: "GROQ_API_KEY",
            environment: ["GROQ_API_KEY": "  "],
            secretStore: store
        )
        #expect(missing == ResolvedSecret(value: nil, source: .missing))

        // 5. Keychain also resolves $VAR references before env
        try AppConfigStore.storeSecret("  kc-ref-token  ", account: "DEEPSEEK_API_KEY", secretStore: store)
        let fromRefKeychain = AppConfigStore.resolveSecretWithSource(
            "$DEEPSEEK_API_KEY",
            envVar: nil,
            environment: ["DEEPSEEK_API_KEY": "env-ds"],
            secretStore: store
        )
        #expect(fromRefKeychain == ResolvedSecret(value: "kc-ref-token", source: .keychain))
    }

    @Test("The default test store is isolated from the system Keychain")
    func isolatedSecretStore() {
        #expect(AppConfigStore.defaultSecretStore is InMemorySecretStore)
    }

    @Test("InMemorySecretStore validates empty account/value and supports write/update/delete")
    func inMemorySecretStoreValidationAndCRUD() throws {
        let store = InMemorySecretStore()
        #expect(store.read(account: "DEEPSEEK_API_KEY") == nil)

        #expect(throws: SecretStoreError.emptyAccount) {
            try store.write("sk-123", account: "   ")
        }
        #expect(throws: SecretStoreError.emptyValue) {
            try store.write("   ", account: "DEEPSEEK_API_KEY")
        }

        try store.write("  sk-first  ", account: " DEEPSEEK_API_KEY ")
        #expect(store.read(account: "DEEPSEEK_API_KEY") == "sk-first")

        try store.write("sk-updated", account: "DEEPSEEK_API_KEY")
        #expect(store.read(account: "DEEPSEEK_API_KEY") == "sk-updated")

        try store.delete(account: "DEEPSEEK_API_KEY")
        #expect(store.read(account: "DEEPSEEK_API_KEY") == nil)
    }
}

extension AppConfigTests {
    @Test func geminiHeaderAndFileRedaction() {
        for input in [#"{"GEMINI_API_KEY":"fixtureValue"}"#, #"{"geminiApiKey":"fixtureValue"}"#,
                      "X-Goog-Api-Key: fixtureValue", "x-goog-api-key = 'fixtureValue'", "?key=fixtureValue&alt=json",
                      #"{"x-goog-api-key":"fixtureValue"}"#] {
            #expect(!DiagnosticReportRedactor.redact(input).contains("fixtureValue"))
        }
    }

    @Test func filePreferenceDecodes() throws {
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(AppConfig.default)) as? [String: Any])
        object["preferSecretsFile"] = false
        let decoded = try JSONDecoder().decode(AppConfig.self, from: JSONSerialization.data(withJSONObject: object))
        let result = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        #expect(result["preferSecretsFile"] as? Bool == false)
    }
}

extension AppConfigTests {
    @Test func cachedReadsAndMutationInvalidation() throws {
        let base = InMemorySecretStore()
        let store = CachedSecretStore(base: base)
        let account = "fixture"
        #expect(store.read(account: account) == nil)
        try base.write("first", account: account)
        #expect(store.read(account: account) == "first")
        try base.delete(account: account)
        #expect(store.read(account: account) == "first")
        try store.write("second", account: account)
        #expect(store.read(account: account) == "second")
        try store.delete(account: account)
        #expect(store.read(account: account) == nil)
    }

    @Test func privateFilePriorityAndPermissions() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("secrets.json")
        let account = "GEMINI_API_KEY"
        let base = InMemorySecretStore()
        try base.write("fallback", account: account)
        try GeminiSecretFile.write("fixture", to: url)
        try GeminiSecretFile.write("updated", to: url)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attrs[.posixPermissions] as? Int == 0o600)
        func resolve(_ prefer: Bool) -> ResolvedSecret {
            let store = CachedSecretStore(base: base, file: prefer ? url : nil)
            return AppConfigStore.resolveSecretWithSource(nil, envVar: account, environment: [:], secretStore: store)
        }
        #expect(resolve(true).value == "updated")
        #expect(resolve(true).source.rawValue == "file")
        #expect(resolve(false).value == "fallback")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        #expect(resolve(true).value == "fallback")
    }

    @Test func secretFileStorePermissiveWarningAndAlias() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("secrets.json")

        // Write via alias key with 0600 permissions
        try Data(#"{"geminiApiKey":"alias-secret-value"}"#.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

        var warnedModes: [UInt16] = []
        let resolvedAlias = SecretFileStore.read(
            account: "GEMINI_API_KEY",
            from: url,
            onInsecurePermissions: { warnedModes.append($0) }
        )
        #expect(resolvedAlias == "alias-secret-value")
        #expect(warnedModes.isEmpty)

        // Widening permissions to 0644 must trigger warning and reject file
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        let rejected = SecretFileStore.read(
            account: "GEMINI_API_KEY",
            from: url,
            onInsecurePermissions: { warnedModes.append($0) }
        )
        #expect(rejected == nil)
        #expect(warnedModes == [0o644])
    }

    @Test func cachedSecretStoreHitsBaseOnceAndSupportsExplicitInvalidation() throws {
        final class CountingSecretStore: SecretStore, @unchecked Sendable {
            private let lock = NSLock()
            private var values: [String: String]
            private(set) var readCount = 0

            init(_ initial: [String: String]) { values = initial }
            func read(account: String) -> String? {
                lock.withLock {
                    readCount += 1
                    return values[account]
                }
            }
            func write(_ value: String, account: String) throws {
                lock.withLock { values[account] = value }
            }
            func delete(account: String) throws {
                _ = lock.withLock { values.removeValue(forKey: account) }
            }
        }

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("secrets.json")

        let base = CountingSecretStore(["GEMINI_API_KEY": "keychain-v1"])
        let store = CachedSecretStore(base: base, file: url)

        // First read hits base once, second read served from process cache (no extra Keychain query)
        #expect(store.read(account: "GEMINI_API_KEY") == "keychain-v1")
        #expect(store.read(account: "GEMINI_API_KEY") == "keychain-v1")
        #expect(base.readCount == 1)

        // Writing a 0600 secrets.json then explicitly invalidating picks up the new file immediately
        try SecretFileStore.write("file-v2", account: "GEMINI_API_KEY", to: url)
        #expect(store.read(account: "GEMINI_API_KEY") == "keychain-v1")
        store.invalidate(account: "GEMINI_API_KEY")
        let afterAccountInvalidate = store.resolve("GEMINI_API_KEY")
        #expect(afterAccountInvalidate == ResolvedSecret(value: "file-v2", source: .file))
        #expect(base.readCount == 1)

        // Updating secrets.json + invalidateAll refreshes cache
        try SecretFileStore.write("file-v3", account: "GEMINI_API_KEY", to: url)
        store.invalidateAll()
        #expect(store.resolve("GEMINI_API_KEY") == ResolvedSecret(value: "file-v3", source: .file))
    }

    @Test func diagnosticReportBuilderRedactsGeminiSecretsEndToEnd() {
        var config = AppConfig.default
        config.voice.sttEndpointURL = "https://generativelanguage.googleapis.com/v1beta?key=AIzaSyTestSecretToken123456"
        let dryRun = DryRunEvaluationResult(
            command: "x-goog-api-key: SecretHeader999 geminiApiKey=SecretField888",
            matchedStage: .requiresPerception,
            summary: "ok"
        )
        let report = DiagnosticReportBuilder.buildReport(
            bundleIdentifier: "com.local.aeroclick",
            bundlePath: "/Users/test/Applications/AeroClick.app",
            startupError: nil,
            signingEvaluation: nil,
            permissions: PermissionSnapshot(accessibilityGranted: true, screenRecordingGranted: true, microphoneGranted: true),
            pendingRecheckReport: nil,
            safeModeReason: nil,
            eventTaps: [],
            audioDevice: AudioInputDeviceInfo(deviceID: 1, name: "Built-in Mic", nominalSampleRate: 48000, inputChannelCount: 1),
            micResult: nil,
            screenResult: nil,
            dryRunResult: dryRun,
            config: config
        )
        #expect(!report.contains("AIzaSyTestSecretToken123456"))
        #expect(!report.contains("SecretHeader999"))
        #expect(!report.contains("SecretField888"))
        #expect(report.contains("[REDACTED]"))
    }
}

extension AppConfigTests {
    @Test func legacySearchAndVocabulary() throws {
        var root = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(AppConfig.default)) as? [String: Any])
        root.removeValue(forKey: "searchEngine")
        var voice = try #require(root["voice"] as? [String: Any])
        voice.removeValue(forKey: "customVocabulary")
        root["voice"] = voice
        var config = try JSONDecoder().decode(AppConfig.self, from: JSONSerialization.data(withJSONObject: root))
        #expect(config.effectiveSearchEngine == "google")
        #expect(config.voice.mergedVocabulary.contains("计算器"))
        config.voice.customVocabulary = [" 测试甲 ", "safari", "测试甲", ""]
        let words = config.voice.mergedVocabulary
        #expect(Array(words.prefix(2)) == ["测试甲", "safari"])
        #expect(Set(words.map { $0.lowercased() }).count == words.count)
        #expect(["书签", "搜索", "微信", "飞书", "备忘录", "Chrome"].allSatisfy(words.contains))
        let data = try GeminiTranscribeSTTProvider.buildRequestBody(wavData: Data(), languageCodes: nil, customVocabulary: words)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let gen = try #require(body["generationConfig"] as? [String: Any])
        let audio = try #require(gen["audioTranscriptionConfig"] as? [String: Any])
        #expect(audio["customVocabulary"] as? [String] == words)
    }
}
