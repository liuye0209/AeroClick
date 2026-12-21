import Foundation
import Speech
import os

/// Shared zero-dependency HTTP transport abstraction used by STT and AI providers for deterministic testing.
public protocol HTTPDataTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Scoped to a single request, even when the planner reuses the same session.
private final class RequestMetrics: NSObject, URLSessionTaskDelegate {
    @TaskLocal static var current: RequestMetrics?
    private let fields = OSAllocatedUnfairLock(initialState: [String: String]())

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let t = metrics.transactionMetrics.last else { return }
        func ms(_ start: Date?, _ end: Date?) -> String {
            guard let start, let end, end >= start else { return "na" }
            return String(format: "%.3f", end.timeIntervalSince(start) * 1000)
        }
        // Connection end includes TLS. TTFB includes request upload.
        let times = [
            "dnsMs": ms(t.domainLookupStartDate, t.domainLookupEndDate),
            "tcpMs": ms(t.connectStartDate, t.secureConnectionStartDate ?? t.connectEndDate),
            "tlsMs": ms(t.secureConnectionStartDate, t.secureConnectionEndDate),
            "ttfbMs": ms(t.requestStartDate, t.responseStartDate),
            "requestSendMs": ms(t.requestStartDate, t.requestEndDate),
            "serverWaitMs": ms(t.requestEndDate, t.responseStartDate),
            "responseReadMs": ms(t.responseStartDate, t.responseEndDate),
            "protocol": t.networkProtocolName ?? "na",
            "reused": String(t.isReusedConnection)
        ]
        fields.withLock { $0 = times }
    }

    func publishPlan(to trace: TurnLatency) {
        let times = fields.withLock { $0 }
        trace.append("llmTTFBMs", times["ttfbMs"] ?? "na")
        trace.append("llmRequestSendMs", times["requestSendMs"] ?? "na")
        trace.append("llmServerWaitMs", times["serverWaitMs"] ?? "na")
        trace.append("llmResponseReadMs", times["responseReadMs"] ?? "na")
    }

    func publish(to trace: TurnLatency, status: Int?) {
        let times = fields.withLock { $0 }
        for key in ["dnsMs", "tcpMs", "tlsMs", "ttfbMs", "protocol", "reused", "requestSendMs", "serverWaitMs", "responseReadMs"] {
            trace.append(key, times[key] ?? "na")
        }
        trace.append("httpStatus", status.map(String.init) ?? "na")
    }
}

extension HTTPDataTransport {
    func sendGeminiPlan(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let trace = TurnLatency.current else { return try await send(request) }
        let metrics = RequestMetrics()
        trace.append("llmRequestBytes", String(request.httpBody?.count ?? 0))
        defer { metrics.publishPlan(to: trace) }
        return try await RequestMetrics.$current.withValue(metrics) { try await send(request) }
    }

    func sendBatch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let trace = TurnLatency.current else { return try await send(request) }
        if let start = TurnLatency.batchStart { trace.appendElapsed("sttPreHTTPMs", since: start) }
        let metrics = RequestMetrics()
        var status: Int?
        defer { metrics.publish(to: trace, status: status) }
        let result = try await RequestMetrics.$current.withValue(metrics) { try await send(request) }
        status = result.1.statusCode
        return result
    }
}

extension STTError {
    var retryReason: String {
        switch self {
        case .networkTimeout: "timeout"
        case let .networkError(code, _): "network_\(code)"
        case let .httpError(code, _): "http_\(code)"
        default: "unknown"
        }
    }
}

public struct URLSessionHTTPTransport: HTTPDataTransport {
    /// Process-wide persistent URLSession configured for HTTP/2 multiplexing & keep-alive reuse
    /// across Gemini STT, Gemini Planner, and WebSocket connections without cold TCP/TLS handshakes.
    private static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.httpMaximumConnectionsPerHost = 6
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 45
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    public static let shared = URLSessionHTTPTransport(timeoutInterval: 30)

    public static var sharedWebSocketSession: URLSession {
        sharedSession
    }

    private let session: URLSession
    private let timeoutInterval: TimeInterval

    /// Exposes the underlying `URLSession` for connection-pool identity verification in tests.
    public var underlyingSession: URLSession {
        session
    }

    public init(timeoutInterval: TimeInterval = 30) {
        self.session = Self.sharedSession
        self.timeoutInterval = timeoutInterval
    }

    public init(session: URLSession, timeoutInterval: TimeInterval = 30) {
        self.session = session
        self.timeoutInterval = timeoutInterval
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var effectiveRequest = request
        if effectiveRequest.timeoutInterval == 60 {
            effectiveRequest.timeoutInterval = timeoutInterval
        }
        let (data, response) = try await session.data(for: effectiveRequest, delegate: RequestMetrics.current)
        guard let http = response as? HTTPURLResponse else {
            throw STTError.decodingFailed("Non-HTTP response")
        }
        return (data, http)
    }

    /// Asynchronously warms TCP/TLS/HTTP2 connection to the host origin (zero API key, zero tokens).
    public func prewarm(endpointURL: URL) {
        guard let scheme = endpointURL.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = endpointURL.host,
              let originURL = URL(string: "\(scheme)://\(host)/")
        else {
            return
        }
        var req = URLRequest(url: originURL)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 5
        let activeSession = session
        Task.detached(priority: .utility) {
            _ = try? await activeSession.data(for: req)
        }
    }
}

/// Shared by speech recognition and planning. Never include the server's body in the HUD.
enum HTTPFailureKind: String, Sendable {
    case invalidParameters = "请求参数无效"
    case unauthorized = "API Key 无效或未授权"
    case forbidden = "权限或配额受限"
    case unavailable = "模型不可用或地址错误"
    case rateLimited = "触发限流"
    case client = "请求错误"
    case server = "服务异常"
    case other = ""

    init(status: Int) {
        switch status {
        case 400: self = .invalidParameters
        case 401: self = .unauthorized
        case 403: self = .forbidden
        case 404: self = .unavailable
        case 429: self = .rateLimited
        case 400..<500: self = .client
        case 500..<600: self = .server
        default: self = .other
        }
    }

    static func message(_ status: Int) -> String {
        let reason = Self(status: status).rawValue
        return reason.isEmpty ? "HTTP \(status)" : "HTTP \(status) \(reason)"
    }
}

public enum STTError: Error, Sendable, Equatable {
    case emptyAudio
    case emptyTranscript
    case missingAPIKey(envVar: String)
    case invalidEndpoint(String)
    case networkTimeout
    case networkError(code: Int, message: String)
    case httpError(statusCode: Int, message: String)
    case decodingFailed(String)
    case appleSpeechUnauthorized(status: String)
    case appleSpeechUnavailable
    case recognitionFailed(String)
    case liveRecognitionFailed

    public static func hudMessage(for error: Error) -> String {
        if let sttError = error as? STTError {
            switch sttError {
            case .emptyAudio:
                return "识别失败：未录到音频"
            case .emptyTranscript:
                return "识别失败：未识别到有效语音"
            case .missingAPIKey(envVar: "GEMINI_API_KEY"):
                return AppConfigStore.missingGeminiKey(stage: "STT")
            case let .missingAPIKey(envVar):
                return "缺少 API Key (\(envVar))"
            case .invalidEndpoint:
                return "识别失败：STT 地址无效"
            case .networkTimeout:
                return "识别失败：网络超时"
            case let .networkError(code, _):
                switch code {
                case URLError.notConnectedToInternet.rawValue, URLError.networkConnectionLost.rawValue:
                    return "识别失败：网络未连接"
                case URLError.cannotFindHost.rawValue, URLError.cannotConnectToHost.rawValue:
                    return "识别失败：无法连接服务器"
                case URLError.secureConnectionFailed.rawValue, URLError.serverCertificateUntrusted.rawValue:
                    return "识别失败：TLS/代理证书错误"
                default:
                    return "识别失败：网络错误(\(code))"
                }
            case let .httpError(statusCode, _):
                return "识别失败：\(HTTPFailureKind.message(statusCode))"
            case .decodingFailed:
                return "识别失败：响应解析失败"
            case .appleSpeechUnauthorized:
                return "识别失败：本地语音未授权"
            case .appleSpeechUnavailable:
                return "识别失败：本地识别不可用"
            case .liveRecognitionFailed:
                return "识别失败：Gemini Live 转写出错"
            case .recognitionFailed:
                return "识别失败：本地转写出错"
            }
        }
        if let urlError = error as? URLError {
            if urlError.code == .timedOut {
                return "识别失败：网络超时"
            }
            return "识别失败：网络错误(\(urlError.code.rawValue))"
        }
        return "语音识别失败"
    }
}

/// Pure transcript sanitizer removing Whisper non-speech noise markers (`[BLANK_AUDIO]`, `(coughing)`, `♪`, etc.)
/// and rejecting transcripts that contain no meaningful letters, digits, or CJK characters.
public enum STTTranscriptCleaner: Sendable {
    private static let noisePatterns: [String] = [
        #"\[[^\]]*\]"#,
        #"\([^)]*\)"#,
        #"（[^）]*）"#,
        #"<\|[^|]*\|>"#,
        #"[♪♫♬♩🎵🎶]+"#,
    ]

    public static func clean(_ raw: String) -> String {
        var text = raw
        for pattern in noisePatterns {
            text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func hasMeaningfulContent(_ cleaned: String) -> Bool {
        cleaned.unicodeScalars.contains { scalar in
            CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar)
        }
    }

    // Anchor to the utterance so "输入 …" / "search for …" can quote a refusal.
    private static let refusalPatterns = [
        #"(?i)^(?:[“"']\s*)?(?:(?:i['’]m |i am )?sorry[,.! ]+(?:but )?)?i (?:can(?:not|'t|’t| not)|am unable to) (?:do (?:that|this)|(?:perform|execute|complete|process) (?:that|this|the|your) (?:action|task|request|command))\b"#,
        #"^[「“"]?(?:(?:很|非常)?抱歉|对不起|對不起)?[，,。！!\s]*我?(?:无法|無法|不能|没法|沒法)(?:为您|为你|為您|為你)?(?:帮你|帮您|幫你|幫您|(?:执行|執行|完成|处理|處理)(?:此|这个|這個|这项|這項|该|該|您的|你的|這一|这一)?(?:操作|任务|任務|请求|請求|指令|命令))"#,
        #"(?i)^(?:[“"']\s*)?(?:as an ai\b|(?:(?:i['’]m |i am )?sorry[,.! ]+(?:but )?)?i (?:can(?:not|'t|’t| not)|am unable to) (?:assist|help|comply|provide|transcribe|fulfill)\b)"#,
        #"^[「“"]?(?:(?:很|非常)?抱歉|对不起|對不起)?[，,。！!\s]*(?:作为(?:一个)?(?:人工智能|AI)|我(?:无法|無法|不能|没法)(?:为您|为你|為您|為你)?(?:协助|協助|帮助|幫助|提供帮助|提供協助|满足|完成该请求|转写|轉寫))"#,
    ]

    public static func cleanAndValidate(_ raw: String) -> String? {
        let cleaned = clean(raw)
        guard hasMeaningfulContent(cleaned),
              !refusalPatterns.contains(where: { cleaned.range(of: $0, options: .regularExpression) != nil })
        else { return nil }
        return cleaned
    }
}

/// Cloud-first OpenAI-compatible `/audio/transcriptions` STT client (Groq Whisper / OpenAI Whisper).
public struct CloudWhisperSTTProvider: STTProvider {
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
        model: String,
        apiKey: String,
        apiKeyEnvName: String = "GROQ_API_KEY",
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
            AeroLogger.audio.warning("STT cloud rejected empty WAV (bytes=\(wavData.count, privacy: .public))")
            throw STTError.emptyAudio
        }
        guard !apiKey.isEmpty else {
            AeroLogger.audio.error(
                "STT cloud aborted: empty API key (envVar=\(self.apiKeyEnvName, privacy: .public), apiKeyPresent=false, keySource=\(SecretSource.missing.rawValue, privacy: .public))"
            )
            throw STTError.missingAPIKey(envVar: apiKeyEnvName)
        }
        guard !model.isEmpty else {
            AeroLogger.audio.error("STT cloud aborted: empty STT model")
            throw STTError.invalidEndpoint("Missing STT model")
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.buildMultipartBody(
            wavData: wavData,
            model: model,
            language: language,
            boundary: boundary
        )

        let host = endpointURL.host ?? endpointURL.absoluteString
        let langLabel = language ?? "auto"
        AeroLogger.audio.info(
            "STT cloud request: host=\(host, privacy: .public) model=\(self.model, privacy: .public) language=\(langLabel, privacy: .public) wavBytes=\(wavData.count, privacy: .public) apiKeyPresent=true keySource=\(self.apiKeySource.rawValue, privacy: .public)"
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
                    "STT cloud retryable error (attempt=\(attempt, privacy: .public)/\(Self.maxRetries, privacy: .public), backoffMs=\(delayMs, privacy: .public)): \(sttError.retryReason, privacy: .public)"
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
                "STT cloud network error: host=\(host, privacy: .public) code=\(urlError.code.rawValue, privacy: .public) desc=\(urlError.localizedDescription, privacy: .public)"
            )
            if urlError.code == .timedOut {
                throw STTError.networkTimeout
            }
            throw STTError.networkError(code: urlError.code.rawValue, message: urlError.localizedDescription)
        } catch {
            AeroLogger.audio.error(
                "STT cloud transport error: host=\(host, privacy: .public) desc=\(error.localizedDescription, privacy: .public)"
            )
            throw error
        }

        guard (200..<300).contains(response.statusCode) else {
            let rawDetail = String(data: data.prefix(240), encoding: .utf8) ?? ""
            let safeDetail = DiagnosticReportRedactor.redact(rawDetail)
            AeroLogger.audio.error(
                "STT cloud HTTP error: host=\(host, privacy: .public) status=\(response.statusCode, privacy: .public) body=\(safeDetail, privacy: .public)"
            )
            throw STTError.httpError(statusCode: response.statusCode, message: safeDetail)
        }

        struct WhisperJSONResponse: Decodable {
            let text: String
        }

        let decoded: WhisperJSONResponse
        do {
            decoded = try JSONDecoder().decode(WhisperJSONResponse.self, from: data)
        } catch {
            AeroLogger.audio.error("STT cloud JSON decode failed: \(error.localizedDescription, privacy: .public)")
            throw STTError.decodingFailed(error.localizedDescription)
        }

        guard let cleaned = STTTranscriptCleaner.cleanAndValidate(decoded.text) else {
            AeroLogger.audio.warning(
                "STT cloud produced empty/noise-only transcript (rawLen=\(decoded.text.count, privacy: .public))"
            )
            throw STTError.emptyTranscript
        }

        AeroLogger.audio.info(
            "STT cloud succeeded: status=\(response.statusCode, privacy: .public) textLen=\(cleaned.count, privacy: .public)"
        )
        return STTResult(text: cleaned, detectedLanguage: nil, provider: .cloudOpenAICompatible)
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

    static func buildMultipartBody(
        wavData: Data,
        model: String,
        language: String?,
        boundary: String
    ) -> Data {
        var body = Data()
        let lineBreak = "\r\n"

        func appendString(_ value: String) {
            body.append(Data(value.utf8))
        }

        appendString("--\(boundary)\(lineBreak)")
        appendString("Content-Disposition: form-data; name=\"model\"\(lineBreak)\(lineBreak)")
        appendString("\(model)\(lineBreak)")

        if let language {
            appendString("--\(boundary)\(lineBreak)")
            appendString("Content-Disposition: form-data; name=\"language\"\(lineBreak)\(lineBreak)")
            appendString("\(language)\(lineBreak)")
        }

        appendString("--\(boundary)\(lineBreak)")
        appendString("Content-Disposition: form-data; name=\"response_format\"\(lineBreak)\(lineBreak)")
        appendString("json\(lineBreak)")

        appendString("--\(boundary)\(lineBreak)")
        appendString("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\(lineBreak)")
        appendString("Content-Type: audio/wav\(lineBreak)\(lineBreak)")
        body.append(wavData)
        appendString(lineBreak)

        appendString("--\(boundary)--\(lineBreak)")
        return body
    }
}

/// Thread-safe one-shot execution guard preventing duplicate continuation resumes.
public final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var hasRun = false

    public init() {}

    /// Runs `action` at most once across all threads. Returns `true` if `action` ran on this call.
    @discardableResult
    public func perform(_ action: () -> Void) -> Bool {
        lock.lock()
        if hasRun {
            lock.unlock()
            return false
        }
        hasRun = true
        lock.unlock()
        action()
        return true
    }
}

/// Zero-key macOS native `SFSpeechRecognizer` fallback (strictly on-device).
public struct AppleSpeechSTTProvider: STTProvider {
    private let localeIdentifier: String?

    public init(localeIdentifier: String? = nil) {
        self.localeIdentifier = localeIdentifier
    }

    /// Returns ordered locale candidates strictly prioritizing `configured -> zh-CN -> Locale.current`.
    public static func candidateLocaleIdentifiers(
        configured: String?,
        current: Locale = .current
    ) -> [String] {
        var candidates: [String] = []
        var seenLower: Set<String> = []

        func appendUnique(_ raw: String?) {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return
            }
            let normalized = (trimmed.caseInsensitiveCompare("zh") == .orderedSame) ? "zh-CN" : trimmed
            let key = normalized.lowercased()
            if seenLower.insert(key).inserted {
                candidates.append(normalized)
            }
        }

        appendUnique(VoiceConfig.normalizedSTTLanguage(configured))
        appendUnique("zh-CN")
        appendUnique(current.identifier)
        appendUnique("en-US")
        return candidates
    }

    /// Pure testable locale selector using `configured -> zh-CN -> Locale.current` priority.
    public static func selectLocaleIdentifier(
        configured: String?,
        current: Locale = .current,
        isSupported: (String) -> Bool
    ) -> String? {
        candidateLocaleIdentifiers(configured: configured, current: current).first(where: isSupported)
    }

    public func transcribe(wavData: Data) async throws -> STTResult {
        guard wavData.count > 44 else {
            throw STTError.emptyAudio
        }

        let authStatus = await PermissionGate.requestSpeechRecognitionAccess()
        guard authStatus == .authorized else {
            let statusLabel = Self.authorizationStatusLabel(authStatus)
            AeroLogger.audio.error(
                "STT appleNative blocked: speech recognition authStatus=\(statusLabel, privacy: .public)"
            )
            throw STTError.appleSpeechUnauthorized(status: statusLabel)
        }

        let recognizer = Self.resolveRecognizer(preferredLocaleID: localeIdentifier)
        guard let recognizer, recognizer.isAvailable else {
            let localeID = recognizer?.locale.identifier ?? (localeIdentifier ?? "zh-CN")
            AeroLogger.audio.error(
                "STT appleNative unavailable: locale=\(localeID, privacy: .public)"
            )
            throw STTError.appleSpeechUnavailable
        }

        guard recognizer.supportsOnDeviceRecognition else {
            AeroLogger.audio.error(
                "STT appleNative on-device recognition unsupported: locale=\(recognizer.locale.identifier, privacy: .public)"
            )
            throw STTError.appleSpeechUnavailable
        }

        AeroLogger.audio.info(
            "STT appleNative request (onDevice=true): locale=\(recognizer.locale.identifier, privacy: .public) wavBytes=\(wavData.count, privacy: .public)"
        )

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("aeroclick-stt-\(UUID().uuidString).wav")
        try wavData.write(to: tempURL, options: .atomic)
        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        let transcript = try await Self.recognize(fileURL: tempURL, using: recognizer)
        guard let cleaned = STTTranscriptCleaner.cleanAndValidate(transcript) else {
            AeroLogger.audio.warning(
                "STT appleNative produced empty/noise-only transcript (rawLen=\(transcript.count, privacy: .public))"
            )
            throw STTError.emptyTranscript
        }
        AeroLogger.audio.info("STT appleNative succeeded: textLen=\(cleaned.count, privacy: .public)")
        return STTResult(
            text: cleaned,
            detectedLanguage: nil,
            provider: .appleSpeechFallback
        )
    }

    private static func authorizationStatusLabel(_ status: SFSpeechRecognizerAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .authorized: return "authorized"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }

    private static func resolveRecognizer(preferredLocaleID: String?) -> SFSpeechRecognizer? {
        let candidates = candidateLocaleIdentifiers(configured: preferredLocaleID)
        var firstAvailable: SFSpeechRecognizer?
        for identifier in candidates {
            guard let rec = SFSpeechRecognizer(locale: Locale(identifier: identifier)) else {
                continue
            }
            if rec.supportsOnDeviceRecognition && rec.isAvailable {
                return rec
            }
            if firstAvailable == nil {
                firstAvailable = rec
            }
        }
        return firstAvailable
    }

    private static func recognize(fileURL: URL, using recognizer: SFSpeechRecognizer) async throws -> String {
        let request = SFSpeechURLRecognitionRequest(url: fileURL)
        request.shouldReportPartialResults = false
        request.requiresOnDeviceRecognition = true

        return try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            _ = recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    once.perform {
                        AeroLogger.audio.error("STT appleNative recognition error: \(error.localizedDescription, privacy: .public)")
                        continuation.resume(throwing: STTError.recognitionFailed(error.localizedDescription))
                    }
                    return
                }
                if let result, result.isFinal {
                    once.perform {
                        continuation.resume(returning: result.bestTranscription.formattedString)
                    }
                }
            }
        }
    }
}

/// Cloud-first STT router with strict isolation from Apple Speech.
/// Under `.cloudFirst`, `SFSpeechRecognizer` is NEVER referenced, probed, or instantiated (preventing surprise TCC popups).
/// When configured with a valid loopback `localWhisperEndpoint`, `.cloudFirst` may fall back to `LocalWhisperProvider`
/// on missing cloud key, `emptyTranscript`, or 404 or retry-exhausted network/429/5xx errors after a sub-second `/models` probe.
/// Apple Speech is only instantiated when `config.sttStrategy == .appleNative`.
public struct HybridSTTProvider: STTProvider {
    private let config: VoiceConfig
    private let environment: [String: String]
    private let secretStore: any SecretStore
    private let transport: any HTTPDataTransport
    private let fallbackProvider: (any STTProvider)?
    private let cloudRetryDelayNanoseconds: UInt64

    public init(
        config: VoiceConfig,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        secretStore: any SecretStore = AppConfigStore.defaultSecretStore,
        transport: any HTTPDataTransport = URLSessionHTTPTransport(timeoutInterval: 20),
        fallbackProvider: (any STTProvider)? = nil,
        cloudRetryDelayNanoseconds: UInt64 = CloudWhisperSTTProvider.defaultRetryDelayNanoseconds
    ) {
        self.config = config
        self.environment = environment
        self.secretStore = secretStore
        self.transport = transport
        self.fallbackProvider = fallbackProvider
        self.cloudRetryDelayNanoseconds = cloudRetryDelayNanoseconds
    }

    /// Builds a real-time `GeminiLiveSTTProvider` when `.cloudFirst` + `enableLiveSTT` + Gemini endpoint are active.
    /// Returns `nil` for `.appleNative`, disabled live STT, legacy `/audio/transcriptions` endpoints, or missing key.
    public func makeLiveProvider(
        connector: any LiveWebSocketConnecting = URLSessionLiveWebSocketConnector()
    ) -> GeminiLiveSTTProvider? {
        guard config.sttStrategy == .cloudFirst, config.enableLiveSTT else {
            return nil
        }
        let trimmedEndpoint = config.sttEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let endpointURL = URL(string: trimmedEndpoint),
              let scheme = endpointURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "ws" || scheme == "wss",
              endpointURL.host != nil,
              !endpointURL.path.lowercased().hasSuffix("/audio/transcriptions")
        else {
            return nil
        }
        let resolvedSecret = AppConfigStore.resolveSecretWithSource(
            config.sttAPIKey,
            envVar: config.sttAPIKeyEnv,
            environment: environment,
            secretStore: secretStore
        )
        AeroLogger.audio.notice("Gemini Live STT keySource=\(resolvedSecret.source.rawValue, privacy: .public)")
        guard let apiKey = resolvedSecret.value else {
            return nil
        }
        let liveModel = config.sttLiveModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return GeminiLiveSTTProvider(
            endpointURL: endpointURL,
            model: liveModel.isEmpty ? GeminiLiveSTTProvider.defaultModel : liveModel,
            apiKey: apiKey,
            apiKeyEnvName: config.sttAPIKeyEnv,
            language: config.sttLanguage,
            connector: connector
        )
    }

    public func transcribe(wavData: Data) async throws -> STTResult {
        guard wavData.count > 44 else {
            throw STTError.emptyAudio
        }

        switch config.sttStrategy {
        case .cloudFirst:
            do {
                return try await TurnLatency.$batchStart.withValue(.now) {
                    try await transcribeCloud(wavData: wavData)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard Self.shouldFallbackToLocalWhisper(error),
                      let localResult = try await tryLocalWhisperFallback(wavData: wavData, reason: error)
                else {
                    throw error
                }
                return localResult
            }

        case .appleNative:
            AeroLogger.audio.info(
                "STT router [appleNative]: wavBytes=\(wavData.count, privacy: .public)"
            )
            let native = fallbackProvider ?? AppleSpeechSTTProvider(localeIdentifier: config.effectiveSTTLanguage)
            return try await native.transcribe(wavData: wavData)
        }
    }

    func prewarmSecret() {
        if config.sttStrategy == .cloudFirst { _ = resolveSecret() }
    }

    private func resolveSecret() -> ResolvedSecret {
        AppConfigStore.resolveSecretWithSource(config.sttAPIKey, envVar: config.sttAPIKeyEnv,
                                               environment: environment, secretStore: secretStore)
    }

    func transcribeCloud(wavData: Data) async throws -> STTResult {
        let start = ContinuousClock.now
        let resolvedSecret = resolveSecret()
        TurnLatency.current?.appendElapsed("secretResolveMs", since: start)
        TurnLatency.current?.setIfAbsent("secretCacheHit", "false")
        guard let apiKey = resolvedSecret.value else {
            AeroLogger.audio.error(
                "STT router [cloudFirst]: missing API key (apiKeyPresent=false, keySource=\(resolvedSecret.source.rawValue, privacy: .public), envVar=\(self.config.sttAPIKeyEnv, privacy: .public); GUI .app does not inherit shell ~/.zshrc)"
            )
            throw STTError.missingAPIKey(envVar: config.sttAPIKeyEnv)
        }
        let trimmedEndpoint = config.sttEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let endpointURL = URL(string: trimmedEndpoint),
              let scheme = endpointURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              endpointURL.host != nil
        else {
            AeroLogger.audio.error(
                "STT router [cloudFirst]: invalid endpoint=\(trimmedEndpoint, privacy: .public)"
            )
            throw STTError.invalidEndpoint(config.sttEndpointURL)
        }
        let langLabel = config.effectiveSTTLanguage ?? "auto"
        let hasLocalFallback = (config.localWhisperEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        let isLegacyWhisperEndpoint = endpointURL.path.lowercased().hasSuffix("/audio/transcriptions")
        AeroLogger.audio.info(
            "STT router [cloudFirst]: protocol=\(isLegacyWhisperEndpoint ? "whisper" : "gemini", privacy: .public) model=\(self.config.sttModel, privacy: .public) host=\(endpointURL.host ?? "", privacy: .public) language=\(langLabel, privacy: .public) apiKeyPresent=true keySource=\(resolvedSecret.source.rawValue, privacy: .public) localFallback=\(hasLocalFallback ? "configured" : "disabled", privacy: .public)"
        )
        if isLegacyWhisperEndpoint {
            let cloud = CloudWhisperSTTProvider(
                endpointURL: endpointURL,
                model: config.sttModel,
                apiKey: apiKey,
                apiKeyEnvName: config.sttAPIKeyEnv,
                apiKeySource: resolvedSecret.source,
                language: config.sttLanguage,
                retryDelayNanoseconds: cloudRetryDelayNanoseconds,
                transport: transport
            )
            return try await cloud.transcribe(wavData: wavData)
        }
        let geminiSTT = GeminiTranscribeSTTProvider(
            endpointURL: endpointURL,
            model: config.sttModel,
            apiKey: apiKey,
            apiKeyEnvName: config.sttAPIKeyEnv,
            apiKeySource: resolvedSecret.source,
            language: config.sttLanguage,
            customVocabulary: config.mergedVocabulary,
            transport: transport
        )
        return try await geminiSTT.transcribe(wavData: wavData)
    }

    private static func shouldFallbackToLocalWhisper(_ error: Error) -> Bool {
        if let sttError = error as? STTError {
            switch sttError {
            case .emptyTranscript, .missingAPIKey, .networkTimeout, .networkError:
                return true
            case let .httpError(statusCode, _):
                return statusCode == 404 || statusCode == 429 || (500..<600).contains(statusCode)
            default:
                return false
            }
        }
        if let urlError = error as? URLError, urlError.code != .cancelled {
            return true
        }
        return false
    }

    private func tryLocalWhisperFallback(wavData: Data, reason: Error) async throws -> STTResult? {
        guard let rawEndpoint = config.localWhisperEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawEndpoint.isEmpty
        else {
            return nil
        }

        guard let local = try? LocalWhisperProvider(
            endpointString: rawEndpoint,
            language: config.sttLanguage
        ) else {
            AeroLogger.audio.warning(
                "STT router [cloudFirst]: ignoring invalid/non-loopback localWhisperEndpoint"
            )
            return nil
        }

        guard await local.probeHealth() else {
            return nil
        }

        AeroLogger.audio.info(
            "STT router [cloudFirst]: falling back to localWhisper after cloud failure (\(String(describing: reason), privacy: .public))"
        )
        do {
            return try await local.transcribe(wavData: wavData)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            AeroLogger.audio.warning(
                "STT router [cloudFirst]: localWhisper fallback failed: \(String(describing: error), privacy: .public)"
            )
            return nil
        }
    }
}
