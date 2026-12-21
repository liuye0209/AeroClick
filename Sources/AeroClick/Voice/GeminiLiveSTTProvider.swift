import Foundation
import os

// MARK: - Testable Native URLSessionWebSocketTask Abstraction

public enum LiveWebSocketMessage: Sendable, Equatable {
    case string(String)
    case data(Data)
}

public protocol LiveWebSocketTasking: Sendable {
    var closeCode: Int? { get }
    var upgradeStatus: Int? { get }
    var closeSummary: String? { get }
    func resume()
    func send(_ message: LiveWebSocketMessage) async throws
    func receive() async throws -> LiveWebSocketMessage
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

public extension LiveWebSocketTasking {
    var closeCode: Int? { nil }
    var upgradeStatus: Int? { nil }
    var closeSummary: String? { nil }
}

public protocol LiveWebSocketConnecting: Sendable {
    func connect(request: URLRequest) -> any LiveWebSocketTasking
}

public final class URLSessionLiveWebSocketTaskBox: LiveWebSocketTasking, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    public init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    public var closeCode: Int? {
        let code = task.closeCode
        return code == .invalid ? nil : code.rawValue
    }

    public var upgradeStatus: Int? { (task.response as? HTTPURLResponse)?.statusCode }

    public var closeSummary: String? {
        guard let data = task.closeReason, !data.isEmpty else { return nil }
        return GeminiLiveServerEvent.safeSummary(String(decoding: data.prefix(512), as: UTF8.self))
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
    case turnComplete(transcript: String?)
    case malformedResponse
    case interrupted
    case serverError(code: Int?, message: String)
    case ignored

    // Only emit known protocol tokens. Never forward arbitrary error or close text.
    static func safeSummary(_ text: String) -> String {
        let statuses = ["INVALID_ARGUMENT", "UNAUTHENTICATED", "PERMISSION_DENIED", "NOT_FOUND",
                        "RESOURCE_EXHAUSTED", "UNAVAILABLE", "INTERNAL", "FAILED_PRECONDITION"]
        let fields = ["inputAudioTranscription", "customVocabulary", "languageCodes", "responseModalities",
                      "automaticActivityDetection", "realtimeInputConfig", "generationConfig", "model",
                      "audio", "quota", "unsupported", "invalid", "permission", "timeout"]
        let status = statuses.first { text.localizedCaseInsensitiveContains($0) }
        let field = fields.first { text.localizedCaseInsensitiveContains($0) }
        let summary = [status, field].compactMap { $0 }.joined(separator: "_")
        return summary.isEmpty ? "unspecified" : summary
    }

    static func parse(
        message: LiveWebSocketMessage,
        onReject: (String) -> Void = { AeroLogger.audio.error("Live STT fingerprint \($0, privacy: .public)") }
    ) -> [GeminiLiveServerEvent] {
        let rawData: Data
        let frameType: String
        switch message {
        case let .string(text):
            frameType = "string"
            rawData = Data(text.utf8)
        case let .data(data):
            frameType = "data"
            rawData = data
        }
        let json = try? JSONSerialization.jsonObject(with: rawData)
        let object = json as? [String: Any]
        func fingerprint() -> String {
            // Keys can also contain user data. Emit only protocol names and count the rest.
            func keys(_ dict: [String: Any]?, allowed: [String]) -> String {
                guard let dict else { return "[]" }
                var names = allowed.filter { dict[$0] != nil }
                let unknown = dict.count - names.count
                if unknown > 0 { names.append("unknown(\(unknown))") }
                return "[" + names.joined(separator: ",") + "]"
            }
            let top = keys(object, allowed: ["error", "goAway", "serverContent", "sessionResumptionUpdate",
                "setupComplete", "toolCall", "toolCallCancellation", "usageMetadata"])
            let content = keys(object?["serverContent"] as? [String: Any], allowed: ["generationComplete",
                "groundingMetadata", "inputTranscription", "interrupted", "modelTurn", "outputTranscription",
                "turnComplete", "turnCompleteReason", "waitingForInput"])
            return "frameType=\(frameType) byteLength=\(rawData.count) jsonParsed=\(json != nil) "
                + "topLevelKeys=\(top) serverContentKeys=\(content)"
        }
        func reject(_ branch: String) -> [GeminiLiveServerEvent] {
            onReject(fingerprint() + " rejectBranch=" + branch)
            return [.malformedResponse]
        }
        guard let root = object else { return reject(json == nil ? "invalidJSON" : "rootNotObject") }
        guard !root.isEmpty else { return reject("emptyRoot") }
        if let value = root["setupComplete"], !(value is [String: Any]) { return reject("setupCompleteNotObject") }
        if let value = root["serverContent"], !(value is [String: Any]) { return reject("serverContentNotObject") }
        if let value = root["error"], !(value is [String: Any]) { return reject("errorNotObject") }
        var events: [GeminiLiveServerEvent] = []

        if root["setupComplete"] != nil {
            events.append(.setupComplete)
        }

        if let errorObj = root["error"] as? [String: Any] {
            let code = errorObj["code"] as? Int
            let message = (errorObj["message"] as? String) ?? "Gemini Live STT server error"
            let status = errorObj["status"] as? String ?? ""
            return [.serverError(code: code, message: safeSummary(status + " " + message))]
        }

        if let sc = root["serverContent"] as? [String: Any] {
            if let value = sc["turnComplete"], !(value is Bool) { return reject("turnCompleteNotBool") }
            if let value = sc["inputTranscription"], !(value is [String: Any]) {
                return reject("inputTranscriptionNotObject")
            }
            if (sc["interrupted"] as? Bool) == true {
                events.append(.interrupted)
            } else if (sc["turnComplete"] as? Bool) == true {
                // SMART replaces the entire buffer. Separate input updates have no ordering
                // guarantee relative to generation/turn completion, so prefer WAV on ambiguity.
                let input = sc["inputTranscription"] as? [String: Any]
                events.append(.turnComplete(transcript: input?["text"] as? String))
            }
        }

        if events.isEmpty {
            let keys = fingerprint()
            AeroLogger.audio.debug("Live STT ignored \(keys, privacy: .public)")
            return [.ignored]
        }
        return events
    }
}

// MARK: - Gemini Live Real-Time Streaming STT Provider

/// Native `URLSessionWebSocketTask` streaming STT client targeting Gemini Live API (`gemini-transcribe-live-1`).
/// Streams 16kHz 16-bit mono PCM in ~100ms chunks (`3200` bytes) with manual endpointing
/// (`automaticActivityDetection.disabled = true`) and accepts only a transcript attached to `turnComplete`.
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

        try Task.checkCancellation()
        request.timeoutInterval = Double(setupTimeoutNanoseconds) / 1_000_000_000
        let wsTask = connector.connect(request: request)
        let session = GeminiLiveSTTSession(
            task: wsTask,
            setupJSON: String(decoding: setupData, as: UTF8.self),
            frameByteSize: frameByteSize,
            setupTimeoutNanoseconds: setupTimeoutNanoseconds,
            finalizationTimeoutNanoseconds: finalizationTimeoutNanoseconds
        )
        await session.start()
        if Task.isCancelled {
            await session.cancel()
            throw CancellationError()
        }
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

    private let latency = TurnLatency.current
    private let setupStart = ContinuousClock.now
    private var state: State = .connecting
    private var pendingPCM = Data()
    private var receiveLoopTask: Task<Void, Never>?
    private var writerTask: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?
    private var finishRequested = false
    private var socketClosed = false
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

    func start() {
        // URLSession starts the handshake at resume(). The same deadline covers
        // the initial send, setupComplete and activityStart, even before release.
        armDeadline(setup: true)
        task.resume()
        receiveLoopTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.runReceiveLoop()
        }
    }

    public func sendPCMChunk(_ pcmData: Data) async {
        guard !isTerminal, !finishRequested, !pcmData.isEmpty else { return }
        guard pcmData.count <= Self.maxPendingPCMBytes - pendingPCM.count else {
            // Never continue with a truncated utterance. Batch has the complete WAV.
            transitionToFailed(STTError.networkTimeout)
            return
        }
        pendingPCM.append(pcmData)
        if case .streaming = state, pendingPCM.count >= frameByteSize {
            scheduleWriter()
        }
    }

    public func finish() async throws -> STTResult {
        let transcript: String = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                switch state {
                case let .completed(text): continuation.resume(returning: text)
                case let .failed(error): continuation.resume(throwing: error)
                case .cancelled: continuation.resume(throwing: CancellationError())
                case .connecting, .streaming, .finishing:
                    completionWaiters.append(continuation)
                    guard !finishRequested else { return }
                    finishRequested = true
                    if case .streaming = state {
                        armDeadline(setup: false)
                        scheduleWriter()
                    }
                }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
        try Task.checkCancellation()
        do {
            return try Self.makeValidatedResult(from: transcript)
        } catch {
            latency?.set("liveFailureStage", "finalize")
            latency?.set("liveFallbackReason", "invalidTranscript")
            throw error
        }
    }

    public func cancel() async {
        guard !isTerminal else { return }
        state = .cancelled
        cleanupSocket()
        resumeAllCompletionWaiters(with: .failure(CancellationError()))
    }

    private var isTerminal: Bool {
        switch state {
        case .completed, .failed, .cancelled: true
        case .connecting, .streaming, .finishing: false
        }
    }

    private func armDeadline(setup: Bool) {
        deadlineTask?.cancel()
        let delay = setup ? setupTimeoutNanoseconds : finalizationTimeoutNanoseconds
        deadlineTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            await self?.deadlineExpired()
        }
    }

    private func deadlineExpired() {
        guard !Task.isCancelled else { return }
        transitionToFailed(STTError.networkTimeout)
    }

    private func scheduleWriter() {
        guard writerTask == nil else { return }
        writerTask = Task { [weak self] in
            await self?.drainFrames()
        }
    }

    // Actor reentrancy permits finish() during a suspended send. Only this
    // writer removes bytes or sends activityEnd, and rechecks after each await.
    private func drainFrames() async {
        defer { writerTask = nil }
        do {
            while case .streaming = state {
                if pendingPCM.count >= frameByteSize || (finishRequested && !pendingPCM.isEmpty) {
                    let frame = pendingPCM.prefix(frameByteSize)
                    pendingPCM.removeFirst(frame.count)
                    let payload = try GeminiLiveSTTProvider.buildPCMFramePayload(Data(frame))
                    try await task.send(.string(String(decoding: payload, as: UTF8.self)))
                } else {
                    if finishRequested {
                        state = .finishing
                        try await task.send(.string(Self.activityEndJSON))
                    }
                    return
                }
            }
        } catch {
            transitionToFailed(Self.mapTransportError(error))
        }
    }

    private func runReceiveLoop() async {
        do {
            try await task.send(.string(setupJSON))
        } catch {
            transitionToFailed(Self.mapTransportError(error))
            return
        }
        while !Task.isCancelled && !isTerminal {
            do {
                let message = try await task.receive()
                guard !isTerminal else { return }
                let events = GeminiLiveServerEvent.parse(message: message)
                for event in events {
                    await handleServerEvent(event)
                    if isTerminal { break }
                }
            } catch {
                transitionToFailed(Self.mapTransportError(error))
                break
            }
        }
    }

    private func handleServerEvent(_ event: GeminiLiveServerEvent) async {
        switch event {
        case .setupComplete:
            guard case .connecting = state else { return }
            do {
                try await task.send(.string(Self.activityStartJSON))
            } catch {
                transitionToFailed(Self.mapTransportError(error))
                return
            }
            guard !isTerminal else { return }
            latency?.record("liveSetupMs", since: setupStart)
            state = .streaming
            deadlineTask?.cancel()
            if finishRequested { armDeadline(setup: false) }
            scheduleWriter()
            // Keep receiving failures even while the FIFO writer is backpressured.

        case .malformedResponse:
            transitionToFailed(STTError.liveRecognitionFailed, reason: "malformedResponse")
        case .interrupted:
            transitionToFailed(STTError.liveRecognitionFailed, reason: "interrupted")

        case let .turnComplete(transcript):
            guard case .finishing = state, let transcript, !transcript.isEmpty else {
                transitionToFailed(STTError.emptyTranscript)
                return
            }
            // A response can race the socket completion for activityEnd.
            await writerTask?.value
            transitionToCompleted(transcript)

        case let .serverError(code, message):
            let err: Error = code.map { STTError.httpError(statusCode: $0, message: message) }
                ?? STTError.liveRecognitionFailed
            latency?.set("serverError", (code.map { String($0) + "_" } ?? "") + message)
            transitionToFailed(err, reason: "serverError")

        case .ignored:
            break
        }
    }

    private func transitionToCompleted(_ transcript: String) {
        guard !isTerminal else { return }
        state = .completed(transcript)
        cleanupSocket()
        resumeAllCompletionWaiters(with: .success(transcript))
    }

    private func transitionToFailed(_ error: Error, reason: String? = nil) {
        guard !isTerminal else { return }
        let stage: String
        if case .connecting = state {
            latency?.record("liveSetupMs", since: setupStart)
            stage = "handshake"
        } else {
            stage = finishRequested ? "finalize" : "streaming"
        }
        latency?.set("liveFailureStage", stage)
        latency?.set("liveBeforeRelease", String(latency?.hasReleased == false))
        if let reason { latency?.set("liveFallbackReason", reason) }
        if let summary = task.closeSummary { latency?.setIfAbsent("serverError", summary) }
        state = .failed(error)
        cleanupSocket()
        resumeAllCompletionWaiters(with: .failure(error))
    }

    private func resumeAllCompletionWaiters(with result: Result<String, Error>) {
        let waiters = completionWaiters
        completionWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    private func cleanupSocket() {
        guard !socketClosed else { return }
        // Capture the peer's close code before sending our normal closure.
        if let code = task.closeCode { latency?.set("closeCode", String(code)) }
        if let status = task.upgradeStatus { latency?.set("upgradeStatus", String(status)) }
        socketClosed = true
        pendingPCM = Data()
        deadlineTask?.cancel()
        deadlineTask = nil
        writerTask?.cancel()
        writerTask = nil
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
            return STTError.networkError(code: URLError.cancelled.rawValue, message: "Live transport cancelled")
        }
        if let sttError = error as? STTError {
            return sttError
        }
        if let urlError = error as? URLError {
            if urlError.code == .timedOut {
                return STTError.networkTimeout
            }
            return STTError.networkError(code: urlError.code.rawValue, message: urlError.localizedDescription)
        }
        return STTError.liveRecognitionFailed
    }
}
