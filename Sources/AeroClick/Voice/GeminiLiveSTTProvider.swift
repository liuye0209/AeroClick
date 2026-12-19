import Foundation

// MARK: - Testable Native URLSessionWebSocketTask Abstraction

public enum LiveWebSocketMessage: Sendable, Equatable {
    case string(String)
    case data(Data)
}

public protocol LiveWebSocketTasking: Sendable {
    func resume()
    func send(_ message: LiveWebSocketMessage) async throws
    func receive() async throws -> LiveWebSocketMessage
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

public protocol LiveWebSocketConnecting: Sendable {
    func connect(request: URLRequest) -> any LiveWebSocketTasking
}

public final class URLSessionLiveWebSocketTaskBox: LiveWebSocketTasking, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    public init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    public func resume() {
        task.resume()
    }

    public func send(_ message: LiveWebSocketMessage) async throws {
        switch message {
        case let .string(text):
            try await task.send(.string(text))
        case let .data(data):
            try await task.send(.data(data))
        }
    }

    public func receive() async throws -> LiveWebSocketMessage {
        let received = try await task.receive()
        switch received {
        case let .string(text):
            return .string(text)
        case let .data(data):
            return .data(data)
        @unknown default:
            return .data(Data())
        }
    }

    public func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        task.cancel(with: closeCode, reason: reason)
    }
}

public struct URLSessionLiveWebSocketConnector: LiveWebSocketConnecting {
    private let session: URLSession

    public init(session: URLSession = URLSessionHTTPTransport.sharedWebSocketSession) {
        self.session = session
    }

    public func connect(request: URLRequest) -> any LiveWebSocketTasking {
        URLSessionLiveWebSocketTaskBox(task: session.webSocketTask(with: request))
    }
}

// MARK: - Server Event Parsing

enum GeminiLiveServerEvent: Sendable, Equatable {
    case setupComplete
    case interimTranscript(String)
    case finalTranscript(String)
    case generationComplete
    case turnComplete
    case activityEnd
    case serverError(code: Int?, message: String)
    case ignored

    static func parse(message: LiveWebSocketMessage) -> [GeminiLiveServerEvent] {
        let rawData: Data
        switch message {
        case let .string(text):
            rawData = Data(text.utf8)
        case let .data(data):
            rawData = data
        }
        guard let root = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] else {
            return [.ignored]
        }

        var events: [GeminiLiveServerEvent] = []

        if root["setupComplete"] != nil {
            events.append(.setupComplete)
        }

        if let errorObj = root["error"] as? [String: Any] {
            let code = errorObj["code"] as? Int
            let message = (errorObj["message"] as? String) ?? "Gemini Live STT server error"
            events.append(.serverError(code: code, message: DiagnosticReportRedactor.redact(message)))
        }

        if let sc = root["serverContent"] as? [String: Any] {
            if let interim = sc["interimInputTranscription"] as? [String: Any],
               let text = interim["text"] as? String,
               !text.isEmpty
            {
                events.append(.interimTranscript(text))
            }
            if let input = sc["inputTranscription"] as? [String: Any],
               let text = input["text"] as? String,
               !text.isEmpty
            {
                events.append(.finalTranscript(text))
            }
            if (sc["generationComplete"] as? Bool) == true {
                events.append(.generationComplete)
            }
            if (sc["turnComplete"] as? Bool) == true {
                events.append(.turnComplete)
            }
        }

        if let va = root["voiceActivity"] as? [String: Any],
           let vaType = va["type"] as? String,
           vaType.uppercased() == "ACTIVITY_END"
        {
            events.append(.activityEnd)
        }

        return events.isEmpty ? [.ignored] : events
    }
}

// MARK: - Gemini Live Real-Time Streaming STT Provider

/// Native `URLSessionWebSocketTask` streaming STT client targeting Gemini Live API (`gemini-transcribe-live-1`).
/// Streams 16kHz 16-bit mono PCM in ~100ms chunks (`3200` bytes) with manual endpointing
/// (`automaticActivityDetection.disabled = true`) and resolves immediately on `generationComplete` / `turnComplete`.
public struct GeminiLiveSTTProvider: LiveSTTProvider {
    public static let defaultModel = "gemini-transcribe-live-1"
    /// 100ms @ 16kHz Int16 mono = 1600 samples * 2 bytes = 3200 bytes.
    public static let defaultFrameByteSize = 3_200
    public static let defaultSetupTimeoutNanoseconds: UInt64 = 2_500_000_000
    public static let defaultFinalizationTimeoutNanoseconds: UInt64 = 3_500_000_000

    public static let defaultCustomVocabulary: [String] = [
        "Safari", "Chrome", "Arc", "WeChat", "微信", "Terminal", "终端",
        "Xcode", "Cursor", "VS Code", "Finder", "访达", "GitHub", "Slack",
        "Mail", "Notes", "备忘录", "AeroClick", "Spotlight", "iTerm",
        "清屏", "刷新", "新建标签页", "撤销", "查找", "向上滚动", "向下滚动",
    ]

    private let endpointURL: URL
    private let model: String
    private let apiKey: String
    private let apiKeyEnvName: String
    private let language: String?
    private let customVocabulary: [String]
    private let connector: any LiveWebSocketConnecting
    private let frameByteSize: Int
    private let setupTimeoutNanoseconds: UInt64
    private let finalizationTimeoutNanoseconds: UInt64

    public init(
        endpointURL: URL,
        model: String = defaultModel,
        apiKey: String,
        apiKeyEnvName: String = "GEMINI_API_KEY",
        language: String? = "zh",
        customVocabulary: [String] = defaultCustomVocabulary,
        connector: any LiveWebSocketConnecting = URLSessionLiveWebSocketConnector(),
        frameByteSize: Int = defaultFrameByteSize,
        setupTimeoutNanoseconds: UInt64 = defaultSetupTimeoutNanoseconds,
        finalizationTimeoutNanoseconds: UInt64 = defaultFinalizationTimeoutNanoseconds
    ) {
        self.endpointURL = endpointURL
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = trimmedModel.isEmpty ? Self.defaultModel : trimmedModel
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKeyEnvName = apiKeyEnvName
        self.language = VoiceConfig.normalizedSTTLanguage(language)
        self.customVocabulary = customVocabulary
        self.connector = connector
        self.frameByteSize = max(640, frameByteSize)
        self.setupTimeoutNanoseconds = setupTimeoutNanoseconds
        self.finalizationTimeoutNanoseconds = finalizationTimeoutNanoseconds
    }

    /// Derives the Gemini Live BidiGenerateContent WebSocket URL from an HTTP(S) base URL or explicit WSS URL.
    public static func resolveWebSocketURL(from endpointURL: URL) -> URL? {
        let raw = endpointURL.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if raw.lowercased().hasPrefix("wss://") || raw.lowercased().hasPrefix("ws://") {
            return URL(string: raw)
        }
        guard var components = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false),
              let host = components.host, !host.isEmpty
        else {
            return nil
        }
        let wsScheme = (components.scheme?.lowercased() == "http") ? "ws" : "wss"
        let trimmedPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let apiVersion: String
        if let firstSegment = trimmedPath.split(separator: "/").first,
           firstSegment.lowercased().hasPrefix("v")
        {
            apiVersion = String(firstSegment)
        } else {
            apiVersion = "v1beta"
        }
        components.scheme = wsScheme
        components.host = host
        components.path = "/ws/google.ai.generativelanguage.\(apiVersion).GenerativeService.BidiGenerateContent"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    public static func buildSetupPayload(
        model: String,
        languageCodes: [String]?,
        customVocabulary: [String]
    ) throws -> Data {
        let normalizedModel = model.hasPrefix("models/") ? model : "models/\(model)"
        var inputAudioTranscription: [String: Any] = [
            "mode": "SMART",
        ]
        if let languageCodes, !languageCodes.isEmpty {
            inputAudioTranscription["languageCodes"] = languageCodes
        }
        if !customVocabulary.isEmpty {
            inputAudioTranscription["customVocabulary"] = customVocabulary
        }

        let payload: [String: Any] = [
            "setup": [
                "model": normalizedModel,
                "generationConfig": [
                    "responseModalities": ["TEXT"],
                ],
                "inputAudioTranscription": inputAudioTranscription,
                "realtimeInputConfig": [
                    "automaticActivityDetection": [
                        "disabled": true,
                    ],
                ],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    public static func buildPCMFramePayload(_ pcmChunk: Data) throws -> Data {
        let payload: [String: Any] = [
            "realtimeInput": [
                "audio": [
                    "mimeType": "audio/pcm;rate=16000",
                    "data": pcmChunk.base64EncodedString(),
                ],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    public func startSession() async throws -> any LiveSTTSession {
        guard !apiKey.isEmpty else {
            throw STTError.missingAPIKey(envVar: apiKeyEnvName)
        }
        guard let wsURL = Self.resolveWebSocketURL(from: endpointURL) else {
            throw STTError.invalidEndpoint(endpointURL.absoluteString)
        }

        let languageCodes = GeminiTranscribeSTTProvider.resolveLanguageCodes(from: language)
        let setupData = try Self.buildSetupPayload(
            model: model,
            languageCodes: languageCodes,
            customVocabulary: customVocabulary
        )

        var request = URLRequest(url: wsURL)
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        let wsTask = connector.connect(request: request)
        let session = GeminiLiveSTTSession(
            task: wsTask,
            setupJSON: String(decoding: setupData, as: UTF8.self),
            frameByteSize: frameByteSize,
            setupTimeoutNanoseconds: setupTimeoutNanoseconds,
            finalizationTimeoutNanoseconds: finalizationTimeoutNanoseconds
        )
        await session.start()
        return session
    }
}

// MARK: - Streaming Session State Machine

public actor GeminiLiveSTTSession: LiveSTTSession {
    private enum State {
        case connecting
        case streaming
        case finishing
        case completed(String)
        case failed(Error)
        case cancelled
    }

    private static let activityStartJSON = #"{"realtimeInput":{"activityStart":{}}}"#
    private static let activityEndJSON = #"{"realtimeInput":{"activityEnd":{}}}"#
    private static let maxPendingPCMBytes = 16_000 * 2 * 30 // 30s safety cap

    private let task: any LiveWebSocketTasking
    private let setupJSON: String
    private let frameByteSize: Int
    private let setupTimeoutNanoseconds: UInt64
    private let finalizationTimeoutNanoseconds: UInt64

    private var state: State = .connecting
    private var pendingPCM = Data()
    private var finalizedSegments: [String] = []
    private var latestInterim: String = ""
    private var receiveLoopTask: Task<Void, Never>?
    private var setupWaiters: [CheckedContinuation<Void, Error>] = []
    private var completionWaiters: [CheckedContinuation<String, Error>] = []

    init(
        task: any LiveWebSocketTasking,
        setupJSON: String,
        frameByteSize: Int,
        setupTimeoutNanoseconds: UInt64,
        finalizationTimeoutNanoseconds: UInt64
    ) {
        self.task = task
        self.setupJSON = setupJSON
        self.frameByteSize = frameByteSize
        self.setupTimeoutNanoseconds = setupTimeoutNanoseconds
        self.finalizationTimeoutNanoseconds = finalizationTimeoutNanoseconds
    }

    func start() async {
        task.resume()
        receiveLoopTask = Task { [weak self] in
            await self?.runReceiveLoop()
        }
        do {
            try await task.send(.string(setupJSON))
        } catch {
            transitionToFailed(Self.mapTransportError(error))
        }
    }

    public func sendPCMChunk(_ pcmData: Data) async {
        guard !pcmData.isEmpty else { return }
        switch state {
        case .connecting:
            appendPendingPCM(pcmData)
        case .streaming:
            appendPendingPCM(pcmData)
            await flushFrames(flushRemainder: false)
        case .finishing, .completed, .failed, .cancelled:
            return
        }
    }

    public func finish() async throws -> STTResult {
        switch state {
        case let .completed(rawText):
            return try Self.makeValidatedResult(from: rawText)
        case let .failed(err):
            throw err
        case .cancelled:
            throw CancellationError()
        case .connecting:
            try await waitForSetupWithTimeout()
        case .streaming, .finishing:
            break
        }

        if case let .completed(rawText) = state {
            return try Self.makeValidatedResult(from: rawText)
        }
        if case let .failed(err) = state {
            throw err
        }

        state = .finishing
        await flushFrames(flushRemainder: true)

        do {
            try await task.send(.string(Self.activityEndJSON))
        } catch {
            let mapped = Self.mapTransportError(error)
            transitionToFailed(mapped)
            throw mapped
        }

        let rawTranscript = try await waitForCompletionWithTimeout()
        cleanupSocket()
        return try Self.makeValidatedResult(from: rawTranscript)
    }

    public func cancel() async {
        guard !isTerminal else { return }
        state = .cancelled
        pendingPCM.removeAll(keepingCapacity: false)
        resumeAllSetupWaiters(with: .failure(CancellationError()))
        resumeAllCompletionWaiters(with: .failure(CancellationError()))
        cleanupSocket()
    }

    // MARK: - Internal State Transitions

    private var isTerminal: Bool {
        switch state {
        case .completed, .failed, .cancelled:
            return true
        case .connecting, .streaming, .finishing:
            return false
        }
    }

    private func appendPendingPCM(_ data: Data) {
        let remaining = Self.maxPendingPCMBytes - pendingPCM.count
        guard remaining > 0 else { return }
        if data.count <= remaining {
            pendingPCM.append(data)
        } else {
            pendingPCM.append(data.prefix(remaining))
        }
    }

    private func flushFrames(flushRemainder: Bool) async {
        while pendingPCM.count >= frameByteSize {
            let frame = pendingPCM.prefix(frameByteSize)
            pendingPCM.removeFirst(frameByteSize)
            await sendPCMFrame(Data(frame))
            if isTerminal { return }
        }
        if flushRemainder && !pendingPCM.isEmpty {
            let tail = pendingPCM
            pendingPCM.removeAll(keepingCapacity: false)
            await sendPCMFrame(tail)
        }
    }

    private func sendPCMFrame(_ frame: Data) async {
        do {
            let payload = try GeminiLiveSTTProvider.buildPCMFramePayload(frame)
            try await task.send(.string(String(decoding: payload, as: UTF8.self)))
        } catch {
            transitionToFailed(Self.mapTransportError(error))
        }
    }

    private func runReceiveLoop() async {
        while !Task.isCancelled && !isTerminal {
            do {
                let message = try await task.receive()
                let events = GeminiLiveServerEvent.parse(message: message)
                for event in events {
                    await handleServerEvent(event)
                    if isTerminal { break }
                }
            } catch {
                if !isTerminal {
                    // If server closed right after delivering final transcript while finishing, honor the transcript.
                    if case .finishing = state {
                        let candidate = assembledTranscript()
                        if !candidate.isEmpty {
                            transitionToCompleted(candidate)
                            break
                        }
                    }
                    transitionToFailed(Self.mapTransportError(error))
                }
                break
            }
        }
    }

    private func handleServerEvent(_ event: GeminiLiveServerEvent) async {
        switch event {
        case .setupComplete:
            guard case .connecting = state else { return }
            state = .streaming
            do {
                try await task.send(.string(Self.activityStartJSON))
            } catch {
                transitionToFailed(Self.mapTransportError(error))
                return
            }
            await flushFrames(flushRemainder: false)
            resumeAllSetupWaiters(with: .success(()))

        case let .interimTranscript(text):
            latestInterim = text

        case let .finalTranscript(text):
            finalizedSegments.append(text)

        case .generationComplete, .turnComplete:
            let finalText = assembledTranscript()
            transitionToCompleted(finalText)

        case .activityEnd:
            let finalText = assembledTranscript()
            if !finalText.isEmpty {
                transitionToCompleted(finalText)
            }

        case let .serverError(code, message):
            let err: Error = code.map { STTError.httpError(statusCode: $0, message: message) }
                ?? STTError.recognitionFailed(message)
            transitionToFailed(err)

        case .ignored:
            break
        }
    }

    private func assembledTranscript() -> String {
        let joined = finalizedSegments.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        if !joined.isEmpty {
            return joined
        }
        return latestInterim.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func waitForSetupWithTimeout() async throws {
        switch state {
        case .streaming, .finishing, .completed:
            return
        case let .failed(err):
            throw err
        case .cancelled:
            throw CancellationError()
        case .connecting:
            break
        }

        let timeoutNs = setupTimeoutNanoseconds
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard !Task.isCancelled else { return }
            await self?.timeoutSetupIfStillConnecting()
        }
        defer { timeoutTask.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                switch state {
                case .streaming, .finishing, .completed:
                    cont.resume()
                case let .failed(err):
                    cont.resume(throwing: err)
                case .cancelled:
                    cont.resume(throwing: CancellationError())
                case .connecting:
                    setupWaiters.append(cont)
                }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    private func timeoutSetupIfStillConnecting() {
        if case .connecting = state {
            transitionToFailed(STTError.networkTimeout)
        }
    }

    private func waitForCompletionWithTimeout() async throws -> String {
        switch state {
        case let .completed(text):
            return text
        case let .failed(err):
            throw err
        case .cancelled:
            throw CancellationError()
        case .connecting, .streaming, .finishing:
            break
        }

        let timeoutNs = finalizationTimeoutNanoseconds
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard !Task.isCancelled else { return }
            await self?.timeoutFinalizationIfIncomplete()
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                switch state {
                case let .completed(text):
                    cont.resume(returning: text)
                case let .failed(err):
                    cont.resume(throwing: err)
                case .cancelled:
                    cont.resume(throwing: CancellationError())
                case .connecting, .streaming, .finishing:
                    completionWaiters.append(cont)
                }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    private func timeoutFinalizationIfIncomplete() {
        guard !isTerminal else { return }
        let partial = assembledTranscript()
        if !partial.isEmpty {
            transitionToCompleted(partial)
        } else {
            transitionToFailed(STTError.networkTimeout)
        }
    }

    private func transitionToCompleted(_ transcript: String) {
        guard !isTerminal else { return }
        state = .completed(transcript)
        pendingPCM.removeAll(keepingCapacity: false)
        resumeAllSetupWaiters(with: .success(()))
        resumeAllCompletionWaiters(with: .success(transcript))
    }

    private func transitionToFailed(_ error: Error) {
        guard !isTerminal else { return }
        state = .failed(error)
        pendingPCM.removeAll(keepingCapacity: false)
        resumeAllSetupWaiters(with: .failure(error))
        resumeAllCompletionWaiters(with: .failure(error))
        cleanupSocket()
    }

    private func resumeAllSetupWaiters(with result: Result<Void, Error>) {
        let waiters = setupWaiters
        setupWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    private func resumeAllCompletionWaiters(with result: Result<String, Error>) {
        let waiters = completionWaiters
        completionWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    private func cleanupSocket() {
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        task.cancel(with: .normalClosure, reason: nil)
    }

    private static func makeValidatedResult(from rawText: String) throws -> STTResult {
        guard let cleaned = STTTranscriptCleaner.cleanAndValidate(rawText) else {
            throw STTError.emptyTranscript
        }
        return STTResult(text: cleaned, detectedLanguage: nil, provider: .cloudGeminiLive)
    }

    private static func mapTransportError(_ error: Error) -> Error {
        if error is CancellationError {
            return CancellationError()
        }
        if let sttError = error as? STTError {
            return sttError
        }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled {
                return CancellationError()
            }
            if urlError.code == .timedOut {
                return STTError.networkTimeout
            }
            return STTError.networkError(code: urlError.code.rawValue, message: urlError.localizedDescription)
        }
        return STTError.recognitionFailed(DiagnosticReportRedactor.redact(error.localizedDescription))
    }
}
