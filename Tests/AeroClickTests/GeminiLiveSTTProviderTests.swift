import Foundation
import Testing
@testable import AeroClick

actor MockLiveWebSocketTask: LiveWebSocketTasking {
    enum RecvStep: Sendable {
        case message(String, delayNanoseconds: UInt64 = 0)
        case error(any Error, delayNanoseconds: UInt64 = 0)
        case hang
        case afterEnd(String)
        case afterBlockedSend(String)
    }

    nonisolated let closeCode: Int? = 1008
    nonisolated let upgradeStatus: Int? = 101
    private(set) var resumed = false
    private(set) var sentStrings: [String] = []
    private(set) var cancelCount = 0
    private var receiveQueue: [RecvStep]
    private var waiters: [CheckedContinuation<LiveWebSocketMessage, Error>] = []

    private let end = AsyncStream<Void>.makeStream()
    private let resumeSend = AsyncStream<Void>.makeStream()
    private let sendBlocked = AsyncStream<Void>.makeStream()
    private var blockSend: String?
    private(set) var sendingBlocked = false

    init(receiveSteps: [RecvStep], blockSend: String? = nil) {
        self.receiveQueue = receiveSteps
        self.blockSend = blockSend
    }

    func unblock() { resumeSend.continuation.finish() }

    func waitForBlockedSend() async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !sendingBlocked, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(sendingBlocked)
    }

    func checkClosedOnce() async {
        let deadline = ContinuousClock.now + .seconds(5)
        while cancelCount == 0, !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(cancelCount == 1)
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
            if let blockSend, text.contains(blockSend) {
                self.blockSend = nil
                sendingBlocked = true
                sendBlocked.continuation.finish()
                for await _ in resumeSend.stream {}
                try Task.checkCancellation()
            }
            sentStrings.append(text)
            if text.contains("activityEnd") { end.continuation.finish() }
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
        case let .afterEnd(text):
            for await _ in end.stream {}
            try Task.checkCancellation()
            return .string(text)
        case let .afterBlockedSend(text):
            for await _ in sendBlocked.stream {}
            try Task.checkCancellation()
            return .string(text)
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
        sendBlocked.continuation.finish()
        end.continuation.finish()
        resumeSend.continuation.finish()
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

final class MockLiveWebSocketConnector: LiveWebSocketConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [MockLiveWebSocketTask]
    private var requests: [URLRequest] = []
    var capturedRequests: [URLRequest] { lock.withLock { requests } }

    init(tasks: [MockLiveWebSocketTask]) {
        self.tasks = tasks
    }

    func connect(request: URLRequest) -> any LiveWebSocketTasking {
        lock.lock()
        defer { lock.unlock() }
        requests.append(request)
        if tasks.isEmpty {
            return MockLiveWebSocketTask(receiveSteps: [.error(URLError(.cannotConnectToHost))])
        }
        return tasks.removeFirst()
    }
}

@Suite("Phase 2A: GeminiLiveSTTProvider Streaming & Persistent Pool")
struct GeminiLiveSTTProviderTests {
    @Test(arguments: ["handshake", "streaming", "finalize"])
    func liveFailureCapturesStageAndSafeSocketDetails(stage: String) async throws {
        let rejection = #"{"error":{"code":400,"status":"INVALID_ARGUMENT","message":"unknown field inputAudioTranscription token=privateFixture audio=mockPCM"}}"#
        let setup = MockLiveWebSocketTask.RecvStep.message(#"{"setupComplete":{}}"#)
        let steps: [MockLiveWebSocketTask.RecvStep] = switch stage {
        case "handshake": [.message(rejection)]
        case "streaming": [setup, .message(#"{"serverContent":{"interrupted":true}}"#)]
        default: [setup, .afterEnd("bad json")]
        }
        let socket = MockLiveWebSocketTask(receiveSteps: steps)
        let trace = TurnLatency()
        let session = try await TurnLatency.$current.withValue(trace) {
            try await GeminiLiveSTTProvider(endpointURL: URL(string: "wss://mock.invalid")!, apiKey: "mock",
                connector: MockLiveWebSocketConnector(tasks: [socket])).startSession()
        }
        if stage == "streaming" { await socket.checkClosedOnce() }
        await #expect(throws: STTError.self) { _ = try await session.finish() }
        let summary = trace.summary
        #expect(summary.contains("liveFailureStage=" + stage))
        #expect(summary.contains("closeCode=1008"))
        #expect(summary.contains("upgradeStatus=101"))
        #expect(!summary.contains("privateFixture"))
        #expect(!summary.contains("mockPCM"))
        switch stage {
        case "handshake": #expect(summary.contains("serverError=400_INVALID_ARGUMENT_inputAudioTranscription"))
        case "streaming": #expect(summary.contains("liveFallbackReason=interrupted"))
        default: #expect(summary.contains("liveFallbackReason=malformedResponse"))
        }
    }

    @Test("Neither a disconnect, activity end nor a timeout commits unfinished speech")
    func incompleteTranscriptFails() async throws {
        for end in [MockLiveWebSocketTask.RecvStep.error(URLError(.networkConnectionLost)), .hang] {
            let socket = MockLiveWebSocketTask(receiveSteps: [
                .message(#"{"setupComplete":{}}"#),
                .message(#"{"serverContent":{"interimInputTranscription":{"text":"删除"}}}"#),
                .message(#"{"voiceActivity":{"type":"ACTIVITY_END"}}"#),
                end,
            ])
            let provider = GeminiLiveSTTProvider(
                endpointURL: URL(string: "wss://mock.invalid")!, apiKey: "mock",
                connector: MockLiveWebSocketConnector(tasks: [socket]),
                finalizationTimeoutNanoseconds: 50_000_000
            )
            let session = try await provider.startSession()
            await #expect(throws: STTError.self) { _ = try await session.finish() }
        }
    }

    @Test("Reject whole model refusals but retain commands quoting one")
    func rejectsRefusals() {
        for text in ["I'm sorry, but I can't assist", "I cannot assist with that.",
                     "As an AI", "As an AI language model, I cannot do that.",
                     "抱歉，我无法协助", "很抱歉，我无法帮助您完成这个请求。", "对不起，我不能提供帮助。"] {
            #expect(STTTranscriptCleaner.cleanAndValidate(text) == nil)
            #expect(STTTranscriptCleaner.cleanAndValidate("输入 " + text) == "输入 " + text)
        }
    }

    @Test("A suspended final PCM send cannot be overtaken by the remaining tail or activityEnd")
    func finishDuringSuspendedSend() async throws {
        let socket = MockLiveWebSocketTask(receiveSteps: [
            .message(#"{"setupComplete":{}}"#),
            .afterEnd(#"{"serverContent":{"inputTranscription":{"text":"打开 Safari"},"turnComplete":true}}"#),
        ], blockSend: "audio/pcm")
        let provider = GeminiLiveSTTProvider(
            endpointURL: URL(string: "wss://mock.invalid")!, apiKey: "mock",
            connector: MockLiveWebSocketConnector(tasks: [socket])
        )
        let session = try await provider.startSession()
        let frame = Data(repeating: 7, count: 3200)
        let tail = Data(repeating: 9, count: 226)
        await session.sendPCMChunk(frame)
        try await socket.waitForBlockedSend()
        await session.sendPCMChunk(tail)
        let finish = Task { try await session.finish() }
        try await Task.sleep(for: .milliseconds(10))
        #expect(await socket.sentStrings.count == 2)
        await socket.unblock()
        #expect(try await finish.value.text == "打开 Safari")
        let sent = await socket.sentStrings
        try #require(sent.count == 5)
        #expect(sent[2].contains(frame.base64EncodedString()))
        #expect(sent[3].contains(tail.base64EncodedString()))
        #expect(sent[4].contains("activityEnd"))
        await session.cancel()
        await socket.checkClosedOnce()
    }

    @Test("The setup deadline covers a stalled socket send or missing setupComplete, before release",
          arguments: [true, false])
    func handshakeDeadline(stallSend: Bool) async throws {
        let socket = MockLiveWebSocketTask(receiveSteps: [.hang], blockSend: stallSend ? "setup" : nil)
        let session = try await GeminiLiveSTTProvider(
            endpointURL: URL(string: "wss://mock.invalid")!, apiKey: "mock",
            connector: MockLiveWebSocketConnector(tasks: [socket]),
            setupTimeoutNanoseconds: 60_000_000
        ).startSession()
        await socket.checkClosedOnce()
        await #expect(throws: STTError.networkTimeout) { _ = try await session.finish() }
        await session.cancel()
        await socket.checkClosedOnce()
    }

    @Test("Early termination, server failure and explicit cancel all close exactly once")
    func terminalSocketCleanup() async throws {
        for event in [#"{"serverContent":{"turnComplete":true}}"#, #"{"error":{"message":"failed"}}"#, "cancel"] {
            let socket = MockLiveWebSocketTask(receiveSteps: event == "cancel" ? [.hang] : [.message(event)])
            let session = try await GeminiLiveSTTProvider(
                endpointURL: URL(string: "wss://mock.invalid")!, apiKey: "mock",
                connector: MockLiveWebSocketConnector(tasks: [socket])
            ).startSession()
            if event == "cancel" { await session.cancel() }
            await socket.checkClosedOnce()
            do {
                _ = try await session.finish()
                Issue.record("Invalid session returned success")
            } catch {
                if event.contains("error") {
                    #expect(STTError.hudMessage(for: error).contains("Gemini Live"))
                }
            }
            await session.cancel()
            await socket.checkClosedOnce()
        }
    }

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

    @Test("拒答、转写失败与合法引用分开处理")
    func p1Refusals() {
        for refusal in ["抱歉，我无法执行此操作。", "对不起，我不能帮你。", "抱歉，无法完成您的请求。",
                        "很抱歉，我無法執行這項操作。", "Sorry, I can't do that.",
                        "I’m sorry, but I cannot perform this action.", "I can't transcribe this audio."] {
            #expect(STTTranscriptCleaner.cleanAndValidate(refusal) == nil)
            #expect(STTTranscriptCleaner.cleanAndValidate("输入 " + refusal) == "输入 " + refusal)
            #expect(STTTranscriptCleaner.cleanAndValidate("search for " + refusal) == "search for " + refusal)
        }
        for command in ["我无法打开微信，请帮我打开", "输入抱歉", "I can't find Safari, open it"] {
            #expect(STTTranscriptCleaner.cleanAndValidate(command) == command)
        }
    }

    @Test("生成完成后仍接收 SMART 最终修订，清空或中断不执行旧文字",
          arguments: ["replace", "clear", "interrupt", "timeout"])
    func p1SmartCompletion(scenario: String) async throws {
        let end: MockLiveWebSocketTask.RecvStep = switch scenario {
        case "replace": .message(#"{"serverContent":{"inputTranscription":{"text":"打开日历"},"turnComplete":true}}"#)
        case "clear": .message(#"{"serverContent":{"inputTranscription":{},"turnComplete":true}}"#)
        case "interrupt": .message(#"{"serverContent":{"interrupted":true,"turnComplete":true}}"#)
        default: .hang
        }
        let socket = MockLiveWebSocketTask(receiveSteps: [
            .message(#"{"setupComplete":{}}"#),
            .afterEnd(#"{"serverContent":{"inputTranscription":{"text":"打开 Safari"}}}"#),
            .message(#"{"serverContent":{"generationComplete":true}}"#), end
        ])
        let session = try await GeminiLiveSTTProvider(
            endpointURL: URL(string: "wss://mock.invalid")!, apiKey: "mock",
            connector: MockLiveWebSocketConnector(tasks: [socket]),
            finalizationTimeoutNanoseconds: 200_000_000
        ).startSession()
        await session.sendPCMChunk(Data(repeating: 1, count: 3200))
        if scenario == "replace" {
            #expect(try await session.finish().text == "打开日历")
        } else {
            await #expect(throws: STTError.self) { _ = try await session.finish() }
        }
        await socket.checkClosedOnce()
    }

    @Test("握手前缓存 PCM，按 100ms 分帧，尾帧结束后接受本轮终态转写")
    func streamsFramesAndResolvesOnTurnComplete() async throws {
        let mockTask = MockLiveWebSocketTask(receiveSteps: [
            .message(#"{"setupComplete":{}}"#, delayNanoseconds: 15_000_000),
            .message(#"{"serverContent":{"interimInputTranscription":{"text":"打开"}}}"#),
            .afterEnd(#"{"serverContent":{"inputTranscription":{"text":"打开 Safari。"},"turnComplete":true}}"#),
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
            .afterEnd(#"{"serverContent":{"inputTranscription":{"text":"[BLANK_AUDIO]"},"turnComplete":true}}"#),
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

@Test func liveRejectFingerprint() {
    let frame = #"{"privateName":"hidden","serverContent":{"inputTranscription":{"text":"私密"},"turnComplete":"bad","privateField":"hidden"}}"#
    let cases: [(LiveWebSocketMessage, String, Bool)] = [
        (.data(Data([0xff])), "invalidJSON", false),
        (.string("[]"), "rootNotObject", true),
        (.string("{}"), "emptyRoot", true),
        (.string(#"{"setupComplete":null}"#), "setupCompleteNotObject", true),
        (.string(#"{"serverContent":false}"#), "serverContentNotObject", true),
        (.string(#"{"error":"hidden"}"#), "errorNotObject", true),
        (.string(#"{"serverContent":{"inputTranscription":1}}"#), "inputTranscriptionNotObject", true),
        (.string(frame), "turnCompleteNotBool", true)
    ]
    for (message, branch, parsed) in cases {
        var logs = [String]()
        let events = GeminiLiveServerEvent.parse(message: message) { logs.append($0) }
        #expect(events == [.malformedResponse])
        #expect(logs.count == 1)
        let log = logs.first ?? ""
        #expect(log.contains("rejectBranch=\(branch)"))
        #expect(log.contains("jsonParsed=\(parsed)"))
        #expect(!log.contains("hidden") && !log.contains("私密") && !log.contains("private"))
        if branch == "turnCompleteNotBool" {
            #expect(log.contains("frameType=string byteLength=\(frame.utf8.count)"))
            #expect(log.contains("topLevelKeys=[serverContent,unknown(1)]"))
            #expect(log.contains("serverContentKeys=[inputTranscription,turnComplete,unknown(1)]"))
        } else if !parsed {
            #expect(log.contains("frameType=data byteLength=1"))
        }
    }
    _ = GeminiLiveServerEvent.parse(message: .string(#"{"setupComplete":{}}"#)) { _ in
        Issue.record("valid frame emitted rejection")
    }
}

@Test func rejectionInterruptsBlockedAudio() async throws {
    let socket = MockLiveWebSocketTask(receiveSteps: [
        .message(#"{"setupComplete":{}}"#),
        .afterBlockedSend("bad")
    ], blockSend: "audio/pcm")
    let session = try await GeminiLiveSTTProvider(
        endpointURL: URL(string: "wss://mock.invalid")!, apiKey: "mock",
        connector: MockLiveWebSocketConnector(tasks: [socket]),
        finalizationTimeoutNanoseconds: 800_000_000
    ).startSession()
    await session.sendPCMChunk(Data(repeating: 1, count: 3200))
    try await socket.waitForBlockedSend()
    await #expect(throws: STTError.liveRecognitionFailed) { _ = try await session.finish() }
    await socket.checkClosedOnce()
}

@Test func liveEmptyContentContinues() async throws {
    let frame = #"{"serverContent":{},"privateName":"hidden"}"#
    let socket = MockLiveWebSocketTask(receiveSteps: [
        .message(frame), .message(#"{"setupComplete":{}}"#),
        .message(#"{"usageMetadata":{}}"#), .afterEnd(frame),
        .afterEnd(#"{"serverContent":{"turnComplete":true,"inputTranscription":{"text":"OK"}}}"#)
    ])
    let session = try await GeminiLiveSTTProvider(endpointURL: URL(string: "wss://mock.invalid")!, apiKey: "mock",
        connector: MockLiveWebSocketConnector(tasks: [socket])).startSession()
    await session.sendPCMChunk(Data(repeating: 1, count: 3200))
    let result = try await session.finish()
    #expect(result.text == "OK")
}
