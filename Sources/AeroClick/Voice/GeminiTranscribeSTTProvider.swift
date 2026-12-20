import Foundation

/// Cloud-first Gemini native `generateContent` audio transcription client (`gemini-transcribe-1`).
public struct GeminiTranscribeSTTProvider: STTProvider {
    private static let maxRetries = 1
    public static let defaultRetryDelayNanoseconds: UInt64 = 500_000_000

    private let endpointURL: URL
    private let model: String
    private let apiKey: String
    private let apiKeyEnvName: String
    private let apiKeySource: SecretSource
    private let language: String?
    private let retryDelayNanoseconds: UInt64
    private let transport: any HTTPDataTransport

    public init(
        endpointURL: URL,
        model: String = "gemini-transcribe-1",
        apiKey: String,
        apiKeyEnvName: String = "GEMINI_API_KEY",
        apiKeySource: SecretSource? = nil,
        language: String? = "zh",
        retryDelayNanoseconds: UInt64 = defaultRetryDelayNanoseconds,
        transport: any HTTPDataTransport = URLSessionHTTPTransport(timeoutInterval: 20)
    ) {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.endpointURL = endpointURL
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKey = trimmedKey
        self.apiKeyEnvName = apiKeyEnvName
        self.apiKeySource = apiKeySource ?? (trimmedKey.isEmpty ? .missing : .config)
        self.language = VoiceConfig.normalizedSTTLanguage(language)
        self.retryDelayNanoseconds = retryDelayNanoseconds
        self.transport = transport
    }

    public func transcribe(wavData: Data) async throws -> STTResult {
        guard wavData.count > 44 else {
            AeroLogger.audio.warning("STT gemini rejected empty WAV (bytes=\(wavData.count, privacy: .public))")
            throw STTError.emptyAudio
        }
        guard !apiKey.isEmpty else {
            AeroLogger.audio.error(
                "STT gemini aborted: empty API key (envVar=\(self.apiKeyEnvName, privacy: .public), apiKeyPresent=false, keySource=\(SecretSource.missing.rawValue, privacy: .public))"
            )
            throw STTError.missingAPIKey(envVar: apiKeyEnvName)
        }
        guard !model.isEmpty else {
            AeroLogger.audio.error("STT gemini aborted: empty STT model")
            throw STTError.invalidEndpoint("Missing STT model")
        }
        guard let targetURL = Self.resolveEndpointURL(baseOrFullURL: endpointURL, model: model) else {
            AeroLogger.audio.error("STT gemini aborted: invalid endpoint URL")
            throw STTError.invalidEndpoint(endpointURL.absoluteString)
        }

        let languageCodes = Self.resolveLanguageCodes(from: language)
        let requestBody = try Self.buildRequestBody(wavData: wavData, languageCodes: languageCodes)

        var request = URLRequest(url: targetURL)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = requestBody

        let host = targetURL.host ?? targetURL.absoluteString
        let langLabel = languageCodes?.joined(separator: ",") ?? "auto"
        AeroLogger.audio.info(
            "STT gemini request: host=\(host, privacy: .public) model=\(self.model, privacy: .public) language=\(langLabel, privacy: .public) wavBytes=\(wavData.count, privacy: .public) apiKeyPresent=true keySource=\(self.apiKeySource.rawValue, privacy: .public)"
        )

        var attempt = 0
        while true {
            do {
                return try await performSingleAttempt(request: request, host: host)
            } catch is CancellationError {
                throw CancellationError()
            } catch let sttError as STTError where attempt < Self.maxRetries && Self.isRetryable(sttError) {
                attempt += 1
                TurnLatency.current?.set("retryCount", String(attempt))
                TurnLatency.current?.append("retryReason", sttError.retryReason)
                let delayMs = retryDelayNanoseconds / 1_000_000
                AeroLogger.audio.warning(
                    "STT gemini retryable error (attempt=\(attempt, privacy: .public)/\(Self.maxRetries, privacy: .public), backoffMs=\(delayMs, privacy: .public)): \(sttError.retryReason, privacy: .public)"
                )
                if retryDelayNanoseconds > 0 {
                    try await Task.sleep(nanoseconds: retryDelayNanoseconds)
                }
            }
        }
    }

    private func performSingleAttempt(request: URLRequest, host: String) async throws -> STTResult {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.sendBatch(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError {
            if urlError.code == .cancelled {
                throw CancellationError()
            }
            AeroLogger.audio.error(
                "STT gemini network error: host=\(host, privacy: .public) code=\(urlError.code.rawValue, privacy: .public) desc=\(urlError.localizedDescription, privacy: .public)"
            )
            if urlError.code == .timedOut {
                throw STTError.networkTimeout
            }
            throw STTError.networkError(code: urlError.code.rawValue, message: urlError.localizedDescription)
        } catch {
            AeroLogger.audio.error(
                "STT gemini transport error: host=\(host, privacy: .public) desc=\(error.localizedDescription, privacy: .public)"
            )
            throw error
        }

        guard (200..<300).contains(response.statusCode) else {
            let rawDetail = String(data: data.prefix(240), encoding: .utf8) ?? ""
            let safeDetail = DiagnosticReportRedactor.redact(rawDetail)
            AeroLogger.audio.error(
                "STT gemini HTTP error: host=\(host, privacy: .public) status=\(response.statusCode, privacy: .public) body=\(safeDetail, privacy: .public)"
            )
            throw STTError.httpError(statusCode: response.statusCode, message: safeDetail)
        }

        let rawText: String
        do {
            rawText = try Self.extractTranscript(from: data)
        } catch {
            AeroLogger.audio.error("STT gemini JSON decode failed: \(error.localizedDescription, privacy: .public)")
            throw STTError.decodingFailed(error.localizedDescription)
        }

        guard let cleaned = STTTranscriptCleaner.cleanAndValidate(rawText) else {
            AeroLogger.audio.warning(
                "STT gemini produced empty/noise-only transcript (rawLen=\(rawText.count, privacy: .public))"
            )
            throw STTError.emptyTranscript
        }

        AeroLogger.audio.info(
            "STT gemini succeeded: status=\(response.statusCode, privacy: .public) textLen=\(cleaned.count, privacy: .public)"
        )
        return STTResult(text: cleaned, detectedLanguage: nil, provider: .cloudGemini)
    }

    private static func isRetryable(_ error: STTError) -> Bool {
        switch error {
        case .networkTimeout, .networkError:
            return true
        case let .httpError(statusCode, _):
            return statusCode == 429 || (500..<600).contains(statusCode)
        default:
            return false
        }
    }

    public static func resolveEndpointURL(baseOrFullURL: URL, model: String) -> URL? {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else { return nil }
        let raw = baseOrFullURL.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.contains(":generateContent") {
            return URL(string: raw)
        }
        let base = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        return URL(string: "\(base)/models/\(trimmedModel):generateContent")
    }

    /// Maps `VoiceConfig.sttLanguage` into BCP-47 `languageCodes` for `audioTranscriptionConfig`.
    /// Returns `nil` for `"auto"` or empty values so `gemini-transcribe-1` auto-detects languages.
    public static func resolveLanguageCodes(from language: String?) -> [String]? {
        guard let normalized = VoiceConfig.normalizedSTTLanguage(language) else {
            return nil
        }

        var codes: [String] = []
        let tokens = normalized
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for token in tokens {
            let mapped: [String]
            switch token.lowercased() {
            case "zh", "zh-cn", "zh-hans", "zh-hans-cn", "cmn-hans-cn":
                mapped = ["cmn-Hans-CN", "en-US"]
            case "zh-tw", "zh-hk", "zh-hant", "cmn-hant-tw":
                mapped = ["cmn-Hant-TW", "en-US"]
            case "en", "en-us":
                mapped = ["en-US"]
            case "ja", "ja-jp":
                mapped = ["ja-JP"]
            case "ko", "ko-kr":
                mapped = ["ko-KR"]
            default:
                mapped = [token]
            }
            for code in mapped where !codes.contains(code) {
                codes.append(code)
            }
        }
        return codes.isEmpty ? nil : codes
    }

    private struct GenerateContentRequest: Encodable {
        struct Content: Encodable {
            struct Part: Encodable {
                struct InlineData: Encodable {
                    let mimeType: String
                    let data: String
                }
                let inlineData: InlineData
            }
            let role: String
            let parts: [Part]
        }

        struct GenerationConfig: Encodable {
            struct AudioTranscriptionConfig: Encodable {
                let mode: String
                let languageCodes: [String]?
            }
            let audioTranscriptionConfig: AudioTranscriptionConfig
        }

        let contents: [Content]
        let generationConfig: GenerationConfig
    }

    private struct GenerateContentResponse: Decodable {
        struct Candidate: Decodable {
            struct Content: Decodable {
                struct Part: Decodable {
                    struct AudioTranscription: Decodable {
                        let text: String?
                    }
                    let text: String?
                    let audioTranscription: AudioTranscription?
                }
                let parts: [Part]?
            }
            let content: Content?
        }
        let candidates: [Candidate]?
    }

    static func buildRequestBody(wavData: Data, languageCodes: [String]?) throws -> Data {
        let payload = GenerateContentRequest(
            contents: [
                .init(
                    role: "user",
                    parts: [
                        .init(
                            inlineData: .init(
                                mimeType: "audio/wav",
                                data: wavData.base64EncodedString()
                            )
                        ),
                    ]
                ),
            ],
            generationConfig: .init(
                audioTranscriptionConfig: .init(
                    mode: "SMART",
                    languageCodes: languageCodes
                )
            )
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(payload)
    }

    static func extractTranscript(from data: Data) throws -> String {
        let decoded = try JSONDecoder().decode(GenerateContentResponse.self, from: data)
        let parts = decoded.candidates?.first?.content?.parts ?? []
        return parts
            .compactMap { part -> String? in
                if let text = part.text, !text.isEmpty {
                    return text
                }
                if let fallback = part.audioTranscription?.text, !fallback.isEmpty {
                    return fallback
                }
                return nil
            }
            .joined(separator: " ")
    }
}
