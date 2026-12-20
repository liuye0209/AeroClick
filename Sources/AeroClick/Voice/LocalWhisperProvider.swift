import Darwin
import Foundation

/// URLSessionTaskDelegate that refuses all HTTP 3xx redirects for local loopback security.
private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Shared ephemeral, proxy-bypassing, redirect-refusing URLSessions for loopback Whisper communication.
private enum LoopbackWhisperSessions {
    private static let noRedirectDelegate = NoRedirectSessionDelegate()

    static let probeSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 0.8
        config.timeoutIntervalForResource = 1.0
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config, delegate: noRedirectDelegate, delegateQueue: nil)
    }()

    static let transcriptionSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 15.0
        config.timeoutIntervalForResource = 20.0
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config, delegate: noRedirectDelegate, delegateQueue: nil)
    }()
}

/// Local loopback OpenAI-compatible Whisper STT provider.
/// Enforces literal loopback IP (`127.0.0.0/8` or `::1`), bypasses system proxies,
/// refuses all 3xx redirects, and supports sub-second `/models` health probing.
public struct LocalWhisperProvider: STTProvider, Sendable {
    public let baseURL: URL
    public let modelsURL: URL
    public let transcriptionURL: URL
    public let model: String
    public let language: String?
    public let probeTimeoutInterval: TimeInterval

    /// Validates that `raw` is an `http`/`https` URL targeting a literal loopback IP (`127.0.0.0/8` or `::1`)
    /// with no userinfo credentials. Rejects `localhost`, public domains, private LAN IPs, and userinfo URLs.
    public static func validateLoopbackURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.user == nil,
              components.password == nil,
              let rawHost = components.host,
              !rawHost.isEmpty,
              let url = components.url
        else {
            return nil
        }

        // Belt-and-suspenders check against userinfo in URL representation.
        guard url.user == nil, url.password == nil else {
            return nil
        }

        guard isLiteralLoopbackIP(rawHost) else {
            return nil
        }

        return url
    }

    private static func isLiteralLoopbackIP(_ host: String) -> Bool {
        // Reject explicit hostname forms like "localhost" immediately.
        let lower = host.lowercased()
        if lower == "localhost" {
            return false
        }

        // IPv4 literal check: inet_pton enforces strict dotted-quad decimal (rejects 127.1 / octal / hex).
        var ipv4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            let hostOrder = UInt32(bigEndian: ipv4.s_addr)
            return (hostOrder >> 24) == 127
        }

        // IPv6 literal check: strip optional brackets, reject zone IDs, require exact ::1 loopback.
        var ipv6Host = host
        if ipv6Host.hasPrefix("["), ipv6Host.hasSuffix("]"), ipv6Host.count >= 2 {
            ipv6Host = String(ipv6Host.dropFirst().dropLast())
        }
        guard !ipv6Host.contains("%") else {
            return false
        }
        var ipv6 = in6_addr()
        if ipv6Host.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            var expected = in6addr_loopback
            return memcmp(&ipv6, &expected, MemoryLayout<in6_addr>.size) == 0
        }

        return false
    }

    private static func deriveEndpoints(from validatedURL: URL) -> (base: URL, models: URL, transcriptions: URL)? {
        let rawString = validatedURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let baseString: String
        if rawString.hasSuffix("/audio/transcriptions") {
            baseString = String(rawString.dropLast("/audio/transcriptions".count))
        } else {
            baseString = rawString
        }

        guard let base = URL(string: baseString),
              let models = URL(string: "\(baseString)/models"),
              let transcriptions = URL(string: "\(baseString)/audio/transcriptions")
        else {
            return nil
        }
        return (base, models, transcriptions)
    }

    public init(
        endpointString: String,
        model: String = "whisper-1",
        language: String? = "zh",
        probeTimeoutInterval: TimeInterval = 0.8
    ) throws {
        guard let validated = Self.validateLoopbackURL(endpointString),
              let derived = Self.deriveEndpoints(from: validated)
        else {
            throw STTError.invalidEndpoint(endpointString)
        }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.baseURL = derived.base
        self.modelsURL = derived.models
        self.transcriptionURL = derived.transcriptions
        self.model = (trimmedModel.isEmpty || trimmedModel.lowercased().hasPrefix("gemini-")) ? "whisper-1" : trimmedModel
        self.language = VoiceConfig.normalizedSTTLanguage(language)
        self.probeTimeoutInterval = min(max(probeTimeoutInterval, 0.1), 1.0)
    }

    /// Lightweight `GET /models` health probe with timeout strictly `<= 1.0s`.
    /// Never blocks or throws; returns `false` on timeout, connection failure, redirect, or non-2xx.
    public func probeHealth() async -> Bool {
        var request = URLRequest(url: modelsURL)
        request.httpMethod = "GET"
        request.timeoutInterval = probeTimeoutInterval

        do {
            let (_, response) = try await LoopbackWhisperSessions.probeSession.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return false
            }
            if (300..<400).contains(http.statusCode) {
                AeroLogger.audio.warning(
                    "STT localWhisper probe blocked redirect: status=\(http.statusCode, privacy: .public)"
                )
                return false
            }
            let ok = (200..<300).contains(http.statusCode)
            if !ok {
                AeroLogger.audio.info(
                    "STT localWhisper probe unhealthy: status=\(http.statusCode, privacy: .public)"
                )
            }
            return ok
        } catch {
            AeroLogger.audio.info(
                "STT localWhisper probe skipped: \(error.localizedDescription, privacy: .public)"
            )
            return false
        }
    }

    public func transcribe(wavData: Data) async throws -> STTResult {
        guard wavData.count > 44 else {
            throw STTError.emptyAudio
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: transcriptionURL)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = CloudWhisperSTTProvider.buildMultipartBody(
            wavData: wavData,
            model: model,
            language: language,
            boundary: boundary
        )

        let langLabel = language ?? "auto"
        AeroLogger.audio.info(
            "STT localWhisper request: host=\(self.transcriptionURL.host ?? "127.0.0.1", privacy: .public) model=\(self.model, privacy: .public) language=\(langLabel, privacy: .public) wavBytes=\(wavData.count, privacy: .public)"
        )

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await LoopbackWhisperSessions.transcriptionSession.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError {
            if urlError.code == .cancelled {
                throw CancellationError()
            }
            if urlError.code == .timedOut {
                throw STTError.networkTimeout
            }
            throw STTError.networkError(code: urlError.code.rawValue, message: urlError.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw STTError.decodingFailed("Non-HTTP response")
        }

        if (300..<400).contains(http.statusCode) {
            AeroLogger.audio.error(
                "STT localWhisper blocked redirect: status=\(http.statusCode, privacy: .public)"
            )
            throw STTError.httpError(statusCode: http.statusCode, message: "Redirect blocked")
        }

        guard (200..<300).contains(http.statusCode) else {
            let rawDetail = String(data: data.prefix(240), encoding: .utf8) ?? ""
            let safeDetail = DiagnosticReportRedactor.redact(rawDetail)
            AeroLogger.audio.error(
                "STT localWhisper HTTP error: status=\(http.statusCode, privacy: .public) body=\(safeDetail, privacy: .public)"
            )
            throw STTError.httpError(statusCode: http.statusCode, message: safeDetail)
        }

        struct WhisperJSONResponse: Decodable {
            let text: String
        }

        let decoded: WhisperJSONResponse
        do {
            decoded = try JSONDecoder().decode(WhisperJSONResponse.self, from: data)
        } catch {
            throw STTError.decodingFailed(error.localizedDescription)
        }

        guard let cleaned = STTTranscriptCleaner.cleanAndValidate(decoded.text) else {
            throw STTError.emptyTranscript
        }

        AeroLogger.audio.info(
            "STT localWhisper succeeded: status=\(http.statusCode, privacy: .public) textLen=\(cleaned.count, privacy: .public)"
        )
        return STTResult(text: cleaned, detectedLanguage: nil, provider: .localWhisper)
    }
}
