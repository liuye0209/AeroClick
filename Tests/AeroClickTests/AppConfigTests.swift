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

    @Test("Default config URL targets ~/.config/aeroclick/config.json")
    func defaultConfigURLUsesAeroClickPath() {
        let path = AppConfigStore.defaultConfigURL.path
        #expect(path.hasSuffix("/.config/aeroclick/config.json"))
    }

    @Test("Loading missing file returns default Option A config")
    func loadMissingFileReturnsDefaultConfig() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let missingURL = dir.appendingPathComponent("config.json")
        let config = try AppConfigStore.load(from: missingURL)

        #expect(config == AppConfig.default)
        #expect(config.interactionMode == .guideOnly)
        #expect(config.voice.sttStrategy == .cloudFirst)
        #expect(config.tts.provider == .systemAVSpeech)
    }

    @Test("Saving and reloading preserves all fields")
    func saveAndReloadRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("nested/config.json")
        var config = AppConfig.default
        config.interactionMode = .authorizedExecute
        config.activeProvider = .gemini
        config.voice.pushToTalkHotkey = "option+space"
        config.tts.provider = .fishAudio

        try AppConfigStore.save(config, to: fileURL)
        let loaded = try AppConfigStore.load(from: fileURL)
        #expect(loaded == config)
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
}
