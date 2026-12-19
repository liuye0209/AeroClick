import Foundation
import Testing
@testable import AeroClick

private actor MockLiveWebSocketTask: LiveWebSocketTasking {
    enum RecvStep: Sendable {
        case message(String, delayNanoseconds: UInt64 = 0)
        case error(any Error, delayNanoseconds: UInt64 = 0)
        case hang
    }

    private(set) var resumed = false
    private(set) var sentStrings: [String] = []
    private(set) var cancelCount = 0
    private var receiveQueue: [RecvStep]
    private var waiters: [CheckedContinuation<LiveWebSocketMessage, Error>] = []

    init(receiveSteps: [RecvStep]) {
        self.receiveQueue = receiveSteps
    }

    nonisolated func resume() {
        Task { await markResumed() }
    }

    private func markResumed() {
        resumed = true
    }

    func send(_ message: LiveWebSocketMessage) async throws {
        switch message {
        case let .string(text):
            sentStrings.append(text)
        case let .data(data):
            sentStrings.append(String(decoding: data, as: UTF8.self))
        }
    }

    func receive() async throws -> LiveWebSocketMessage {
        if receiveQueue.isEmpty {
            throw URLError(.networkConnectionLost)
        }
        let step = receiveQueue.removeFirst()
        switch step {
        case let .message(text, delay):
            if delay > 0 {
                try await Task.sleep(nanoseconds: delay)
            }
            return .string(text)
        case let .error(err, delay):
            if delay > 0 {
                try await Task.sleep(nanoseconds: delay)
            }
            throw err
        case .hang:
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    waiters.append(cont)
                }
            } onCancel: {
                Task { await self.cancelWaiters() }
            }
        }
    }

    nonisolated func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        Task { await markCancelled() }
    }

    private func markCancelled() {
        cancelCount += 1
        cancelWaiters()
    }

    private func cancelWaiters() {
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume(throwing: CancellationError())
        }
    }
}

private final class MockLiveWebSocketConnector: LiveWebSocketConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [MockLiveWebSocketTask]
    private(set) var capturedRequests: [URLRequest] = []

    init(tasks: [MockLiveWebSocketTask]) {
        self.tasks = tasks
    }

    func connect(request: URLRequest) -> any LiveWebSocketTasking {
        lock.lock()
        defer { lock.unlock() }
        capturedRequests.append(request)
        if tasks.isEmpty {
            return MockLiveWebSocketTask(receiveSteps: [.error(URLError(.cannotConnectToHost))])
        }
        return tasks.removeFirst()
    }
}

@Suite("Phase 2A: GeminiLiveSTTProvider Streaming & Persistent Pool")
struct GeminiLiveSTTProviderTests {
    @Test("Resolves Gemini Live BidiGenerateContent WSS URL and authenticates strictly via x-goog-api-key header")
    func resolvesWebSocketURLAndSetupPayload() throws {
        let wsURL = try #require(
            GeminiLiveSTTProvider.resolveWebSocketURL(
                from: URL(string: "https://generativelanguage.googleapis.com/v1beta")!
            )
        )
        #expect(
            wsURL.absoluteString
                == "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        )
        #expect(wsURL.query == nil)

        let setupData = try GeminiLiveSTTProvider.buildSetupPayload(
            model: "gemini-transcribe-live-1",
            languageCodes: ["cmn-Hans-CN", "en-US"],
            customVocabulary: GeminiLiveSTTProvider.defaultCustomVocabulary
        )
        let root = try #require(try JSONSerialization.jsonObject(with: setupData) as? [String: Any])
        let setup = try #require(root["setup"] as? [String: Any])
        #expect(setup["model"] as? String == "models/gemini-transcribe-live-1")

        let gen = try #require(setup["generationConfig"] as? [String: Any])
        #expect(gen["responseModalities"] as? [String] == ["TEXT"])

        let iat = try #require(setup["inputAudioTranscription"] as? [String: Any])
        #expect(iat["mode"] as? String == "SMART")
        #expect(iat["languageCodes"] as? [String] == ["cmn-Hans-CN", "en-US"])
        let vocab = try #require(iat["customVocabulary"] as? [String])
        #expect(vocab.contains("Safari"))
        #expect(vocab.contains("微信"))

        let rt = try #require(setup["realtimeInputConfig"] as? [String: Any])
        let vad = try #require(rt["automaticActivityDetection"] as? [String: Any])
        #expect(vad["disabled"] as? Bool == true)
    }

    @Test("Buffers pre-setup PCM chunks, streams 100ms frames, sends activityEnd, and resolves immediately on generationComplete")
    func streamsFramesAndResolvesOnGenerationComplete() async throws {
        let mockTask = MockLiveWebSocketTask(receiveSteps: [
            .message(#"{"setupComplete":{}}"#, delayNanoseconds: 15_000_000),
            .message(#"{"serverContent":{"interimInputTranscription":{"text":"打开"}}}"#),
            .message(#"{"serverContent":{"inputTranscription":{"text":"打开 Safari。"}}}"#),
            .message(#"{"serverContent":{"generationComplete":true}}"#),
            .hang,
        ])
        let connector = MockLiveWebSocketConnector(tasks: [mockTask])
        let provider = GeminiLiveSTTProvider(
            endpointURL: URL(string: "https://generativelanguage.googleapis.com/v1beta")!,
            model: "gemini-transcribe-live-1",
            apiKey: "fake-live-key",
            language: "zh",
            connector: connector
        )

        let session = try await provider.startSession()

        // Send 7000 bytes (two full 3200-byte 100ms frames + 600-byte tail)
        await session.sendPCMChunk(Data(repeating: 0x11, count: 4000))
        await session.sendPCMChunk(Data(repeating: 0x22, count: 3000))

        let result = try await session.finish()
        #expect(result.text == "打开 Safari。")
        #expect(result.provider == .cloudGeminiLive)

        let req = try #require(connector.capturedRequests.first)
        #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == "fake-live-key")
        #expect(req.url?.query == nil)

        let sent = await mockTask.sentStrings
        // Expect: setup, activityStart, >=2 audio frames, activityEnd
        #expect(sent.count >= 5)
        #expect(sent[0].contains("gemini-transcribe-live-1"))
        #expect(sent[1].contains("activityStart"))
        #expect(sent.contains { $0.contains("audio/pcm;rate=16000") })
        #expect(sent.last?.contains("activityEnd") == true)
    }

    @Test("Throws promptly on WebSocket failure, finalization timeout, and noise-only transcript")
    func failureAndEdgeCases() async throws {
        // 1. Handshake/connect error
        let failTask = MockLiveWebSocketTask(receiveSteps: [
            .error(URLError(.cannotConnectToHost)),
        ])
        let failProvider = GeminiLiveSTTProvider(
            endpointURL: URL(string: "https://generativelanguage.googleapis.com/v1beta")!,
            apiKey: "fake-live-key",
            connector: MockLiveWebSocketConnector(tasks: [failTask]),
            setupTimeoutNanoseconds: 500_000_000,
            finalizationTimeoutNanoseconds: 500_000_000
        )
        let failSession = try await failProvider.startSession()
        await #expect(throws: Error.self) {
            _ = try await failSession.finish()
        }

        // 2. Finalization timeout
        let hangTask = MockLiveWebSocketTask(receiveSteps: [
            .message(#"{"setupComplete":{}}"#),
            .hang,
        ])
        let timeoutProvider = GeminiLiveSTTProvider(
            endpointURL: URL(string: "https://generativelanguage.googleapis.com/v1beta")!,
            apiKey: "fake-live-key",
            connector: MockLiveWebSocketConnector(tasks: [hangTask]),
            setupTimeoutNanoseconds: 500_000_000,
            finalizationTimeoutNanoseconds: 80_000_000
        )
        let hangSession = try await timeoutProvider.startSession()
        await hangSession.sendPCMChunk(Data(repeating: 0x05, count: 3200))
        await #expect(throws: STTError.networkTimeout) {
            _ = try await hangSession.finish()
        }

        // 3. Noise-only transcript throws emptyTranscript (allowing batch fallback)
        let noiseTask = MockLiveWebSocketTask(receiveSteps: [
            .message(#"{"setupComplete":{}}"#),
            .message(#"{"serverContent":{"inputTranscription":{"text":"[BLANK_AUDIO]"}}}"#),
            .message(#"{"serverContent":{"generationComplete":true}}"#),
        ])
        let noiseProvider = GeminiLiveSTTProvider(
            endpointURL: URL(string: "https://generativelanguage.googleapis.com/v1beta")!,
            apiKey: "fake-live-key",
            connector: MockLiveWebSocketConnector(tasks: [noiseTask])
        )
        let noiseSession = try await noiseProvider.startSession()
        await #expect(throws: STTError.emptyTranscript) {
            _ = try await noiseSession.finish()
        }
    }

    @Test("URLSessionHTTPTransport shares persistent URLSession across STT and Planner transports")
    func sharedPersistentURLSessionReuse() {
        let a = URLSessionHTTPTransport.shared
        let b = URLSessionHTTPTransport(timeoutInterval: 20)
        #expect(a.underlyingSession === b.underlyingSession)
    }
}
