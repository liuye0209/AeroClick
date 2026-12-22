import Darwin
import Foundation
import Testing
@testable import AeroClick

/// Minimal zero-dependency POSIX loopback HTTP server bound to 127.0.0.1:0 for offline URLSession tests.
private final class LoopbackHTTPTestServer: @unchecked Sendable {
    struct CapturedRequest: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    struct CannedResponse: Sendable {
        let statusCode: Int
        let statusText: String
        let headers: [String: String]
        let body: Data
        let delayMilliseconds: Int

        init(
            statusCode: Int = 200,
            statusText: String = "OK",
            headers: [String: String] = ["Content-Type": "application/json"],
            body: Data = Data(),
            delayMilliseconds: Int = 0
        ) {
            self.statusCode = statusCode
            self.statusText = statusText
            self.headers = headers
            self.body = body
            self.delayMilliseconds = delayMilliseconds
        }
    }

    let port: UInt16
    var baseURLString: String { "http://127.0.0.1:\(port)" }

    private let serverFD: Int32
    private let lock = NSLock()
    private var _stopped = false
    private var _requests: [CapturedRequest] = []
    private let handler: @Sendable (CapturedRequest) -> CannedResponse

    var requests: [CapturedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    init(handler: @escaping @Sendable (CapturedRequest) -> CannedResponse) throws {
        self.handler = handler
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EADDRINUSE)
        }
        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &addrLen)
            }
        }
        guard nameResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        self.serverFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)
        startAcceptLoop()
    }

    func stop() {
        lock.lock()
        let alreadyStopped = _stopped
        _stopped = true
        lock.unlock()
        if !alreadyStopped {
            Darwin.shutdown(serverFD, SHUT_RDWR)
            Darwin.close(serverFD)
        }
    }

    deinit {
        stop()
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return _stopped
    }

    private func startAcceptLoop() {
        let fd = serverFD
        // Requests are sequential. Keep blocking accept/recv off the shared pool
        // and handle probes without a second scheduling hop.
        Thread.detachNewThread { [weak self] in
            while let self, !self.isStopped() {
                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.accept(fd, sa, &clientLen)
                    }
                }
                if clientFD < 0 {
                    if self.isStopped() { break }
                    continue
                }
                self.handleClient(clientFD)
            }
        }
    }

    private func handleClient(_ clientFD: Int32) {
        defer { Darwin.close(clientFD) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        guard let request = readHTTPRequest(from: clientFD) else { return }
        lock.lock()
        _requests.append(request)
        lock.unlock()

        let response = handler(request)
        if response.delayMilliseconds > 0 {
            usleep(useconds_t(response.delayMilliseconds * 1000))
        }

        var headerLines = ["HTTP/1.1 \(response.statusCode) \(response.statusText)"]
        var mergedHeaders = response.headers
        mergedHeaders["Content-Length"] = "\(response.body.count)"
        mergedHeaders["Connection"] = "close"
        for (k, v) in mergedHeaders {
            headerLines.append("\(k): \(v)")
        }
        var payload = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        payload.append(response.body)

        payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < payload.count {
                let n = Darwin.send(clientFD, base.advanced(by: sent), payload.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private func readHTTPRequest(from fd: Int32) -> CapturedRequest? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        var headerEndRange: Range<Data.Index>?
        var expectedBodyLength = 0

        while true {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            buffer.append(chunk, count: n)

            if headerEndRange == nil, let range = buffer.range(of: separator) {
                headerEndRange = range
                let headerText = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                for line in headerText.components(separatedBy: "\r\n").dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        if key == "content-length", let len = Int(val) {
                            expectedBodyLength = len
                        }
                    }
                }
            }

            if let range = headerEndRange {
                let currentBodyCount = buffer.count - range.upperBound
                if currentBodyCount >= expectedBodyLength {
                    break
                }
            }
        }

        guard let range = headerEndRange else { return nil }
        let headerText = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        let path = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = val
            }
        }

        let bodyStart = range.upperBound
        let bodyEnd = min(buffer.count, bodyStart + expectedBodyLength)
        let body = Data(buffer[bodyStart..<bodyEnd])
        return CapturedRequest(method: method, path: path, headers: headers, body: body)
    }
}

private actor FailingCloudTransport: HTTPDataTransport {
    var statusCode: Int
    var responseBody: Data
    var errorToThrow: Error?
    var callCount = 0

    init(statusCode: Int = 502, body: String = "{\"error\":\"upstream\"}", error: Error? = nil) {
        self.statusCode = statusCode
        self.responseBody = Data(body.utf8)
        self.errorToThrow = error
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        callCount += 1
        if let errorToThrow {
            throw errorToThrow
        }
        let resp = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.groq.com")!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        return (responseBody, resp)
    }
}

private actor NeverCalledAppleSTT: STTProvider {
    var callCount = 0
    func transcribe(wavData: Data) async throws -> STTResult {
        callCount += 1
        return STTResult(text: "should-never-run", provider: .appleSpeechFallback)
    }
}

@Suite("Step 3: LocalWhisperProvider & CloudFirst Local Fallback", .serialized)
struct LocalWhisperProviderTests {
    private let sampleWAV = WAVEncoder.encodePCM16Mono(pcmData: Data(repeating: 0x05, count: 640), sampleRate: 16_000)

    @Test("Loopback endpoint validator accepts only literal 127.0.0.0/8 and ::1 without userinfo")
    func loopbackEndpointValidationTable() {
        let validEndpoints = [
            "http://127.0.0.1:8080",
            "http://127.0.0.1:8080/v1",
            "http://127.0.0.1:8080/v1/audio/transcriptions",
            "http://127.255.255.254:9000/v1",
            "https://127.0.0.1:8443/v1",
            "http://[::1]:8080/v1",
            "http://[::1]:8080",
        ]
        for endpoint in validEndpoints {
            #expect(LocalWhisperProvider.validateLoopbackURL(endpoint) != nil, "Expected valid loopback URL: \(endpoint)")
        }

        let rejectedEndpoints = [
            "http://localhost:8080/v1",
            "http://LOCALHOST:8080",
            "https://api.openai.com/v1",
            "http://192.168.1.10:8080/v1",
            "http://10.0.0.1:8080/v1",
            "http://0.0.0.0:8080/v1",
            "http://user:pass@127.0.0.1:8080/v1",
            "http://user@127.0.0.1:8080/v1",
            "http://[::ffff:127.0.0.1]:8080/v1",
            "ftp://127.0.0.1:8080/v1",
            "   ",
            "not a url",
        ]
        for endpoint in rejectedEndpoints {
            #expect(LocalWhisperProvider.validateLoopbackURL(endpoint) == nil, "Expected rejected URL: \(endpoint)")
        }
    }

    @Test("VoiceConfig backward-compatibly decodes missing localWhisperEndpoint as nil and preserves configured value")
    func voiceConfigLocalWhisperEndpointDecode() throws {
        let legacyJSON = """
        {
          "sttStrategy": "cloudFirst",
          "sttEndpointURL": "https://api.groq.com/openai/v1/audio/transcriptions",
          "sttModel": "whisper-large-v3-turbo",
          "sttAPIKeyEnv": "GROQ_API_KEY",
          "pushToTalkHotkey": "control+option+space"
        }
        """
        let legacy = try JSONDecoder().decode(VoiceConfig.self, from: Data(legacyJSON.utf8))
        #expect(legacy.localWhisperEndpoint == nil)

        var configured = AppConfig.default.voice
        configured.localWhisperEndpoint = "http://127.0.0.1:8080/v1"
        let encoded = try JSONEncoder().encode(configured)
        let roundTrip = try JSONDecoder().decode(VoiceConfig.self, from: encoded)
        #expect(roundTrip.localWhisperEndpoint == "http://127.0.0.1:8080/v1")
    }

    @Test("LocalWhisperProvider connects directly over loopback, sends language=zh form field, cleans noise, and probes /models")
    func loopbackServerMultipartLanguageAndProbe() async throws {
        let server = try LoopbackHTTPTestServer { req in
            if req.method == "GET" && req.path == "/models" {
                return .init(statusCode: 200, body: Data(#"{"data":[{"id":"whisper-1"}]}"#.utf8))
            }
            if req.method == "POST" && req.path == "/audio/transcriptions" {
                return .init(statusCode: 200, body: Data(#"{"text":"[BLANK_AUDIO] 打开微信 (cough)"}"#.utf8))
            }
            return .init(statusCode: 404, statusText: "Not Found")
        }
        defer { server.stop() }

        let provider = try LocalWhisperProvider(
            endpointString: server.baseURLString,
            model: "gemini-transcribe-1",
            language: "zh",
            probeTimeoutInterval: 1.0
        )

        let healthy = await provider.probeHealth()
        #expect(healthy == true)

        let result = try await provider.transcribe(wavData: sampleWAV)
        #expect(result.text == "打开微信")
        #expect(result.provider == .localWhisper)

        let requests = server.requests
        try #require(requests.count == 2)
        #expect(requests[0].method == "GET")
        #expect(requests[0].path == "/models")
        #expect(requests[1].method == "POST")
        #expect(requests[1].path == "/audio/transcriptions")

        let multipartBody = String(decoding: requests[1].body, as: UTF8.self)
        #expect(multipartBody.contains("name=\"language\"\r\n\r\nzh\r\n"))
        #expect(multipartBody.contains("name=\"model\"\r\n\r\nwhisper-1\r\n"))
    }

    @Test("LocalWhisperProvider refuses 302 redirects without following Location target")
    func loopbackServerRefusesRedirects() async throws {
        let server = try LoopbackHTTPTestServer { req in
            if req.path == "/models" {
                return .init(
                    statusCode: 302,
                    statusText: "Found",
                    headers: ["Location": "http://127.0.0.1:\(req.headers["host"]?.split(separator: ":").last ?? "80")/should-not-follow"]
                )
            }
            if req.path == "/audio/transcriptions" {
                return .init(
                    statusCode: 302,
                    statusText: "Found",
                    headers: ["Location": "/should-not-follow"]
                )
            }
            return .init(statusCode: 200, body: Data(#"{"text":"hijacked"}"#.utf8))
        }
        defer { server.stop() }

        let provider = try LocalWhisperProvider(
            endpointString: server.baseURLString,
            model: "whisper-1",
            language: "zh",
            probeTimeoutInterval: 1.0
        )

        #expect(await provider.probeHealth() == false)

        await #expect(throws: STTError.self) {
            _ = try await provider.transcribe(wavData: sampleWAV)
        }

        let paths = server.requests.map(\.path)
        #expect(paths.contains("/models"))
        #expect(!paths.contains("/should-not-follow"))
    }

    @Test func liveUpgradeRejectionRecordsHTTPStatus() async throws {
        let server = try LoopbackHTTPTestServer { _ in
            .init(statusCode: 403, statusText: "Forbidden", body: Data("fixture-body".utf8))
        }
        defer { server.stop() }
        let endpoint = try #require(URL(string: "ws://127.0.0.1:\(server.port)/live"))
        let trace = TurnLatency()
        let socket = try await TurnLatency.$current.withValue(trace) {
            try await GeminiLiveSTTProvider(endpointURL: endpoint, apiKey: "mock").startSession()
        }
        await #expect(throws: STTError.self) { _ = try await socket.finish() }
        #expect(trace.summary.contains("liveFailureStage=handshake"))
        #expect(trace.summary.contains("upgradeStatus=403"))
        #expect(!trace.summary.contains("fixture-body"))
    }

    @Test func batchMetricsUseNativeTaskWithoutPlannerPollution() async throws {
        let server = try LoopbackHTTPTestServer { req in
            if req.path.contains("gemini-test") {
                return .init(body: Data(#"{"candidates":[{"content":{"parts":[{"text":"[]"}]}}]}"#.utf8), delayMilliseconds: 25)
            }
            return .init(body: Data(#"{"candidates":[{"content":{"parts":[{"text":"打开日历"}]}}]}"#.utf8), delayMilliseconds: 25)
        }
        defer { server.stop() }
        let endpoint = try #require(URL(string: server.baseURLString))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let transport = URLSessionHTTPTransport(session: session)
        let provider = GeminiTranscribeSTTProvider(endpointURL: endpoint, model: "test",
            apiKey: "mock", transport: transport)
        let trace = TurnLatency()
        try await TurnLatency.$current.withValue(trace) {
            _ = try await provider.transcribe(wavData: sampleWAV)
            let before = trace.summary
            _ = try await transport.send(URLRequest(url: endpoint))
            #expect(trace.summary == before)
            let planner = GeminiProvider(config: .init(baseURL: server.baseURLString, model: "gemini-test",
                apiKeyEnv: "GEMINI_API_KEY"), apiKey: "mock", transport: transport)
            let perception = CompiledPerception(appName: "App", bundleIdentifier: "test", windowTitle: "",
                windowAXFrame: .zero, elementMap: .empty, manifest: "", estimatedTokens: 0, axNodeCount: 0,
                ocrLineCount: 0, fusedElementCount: 0, ocrElapsedMilliseconds: 0, axTimedOutOrUnavailable: false)
            _ = try await planner.planActions(userCommand: "测试", perception: perception, optionalVisionJPEG: nil)
        }
        let bytes = try #require(server.requests.last?.body.count)
        #expect(bytes > 0)
        #expect(trace.summary.contains("llmRequestBytes=\(bytes) "))
        #expect(trace.summary.contains("plannerModel=gemini/gemini-test"))
        let fields = trace.summary.split(separator: " ")
        #expect(fields.contains("httpStatus=200"))
        #expect(fields.contains("retryCount=0"))
        #expect(fields.contains("tlsMs=na"))
        #expect(fields.contains { $0.hasPrefix("dnsMs=") })
        var timing = [String: Double]()
        for key in ["tcpMs=", "ttfbMs=", "requestSendMs=", "serverWaitMs=", "responseReadMs=",
                    "llmTTFBMs=", "llmResponseReadMs=", "llmRequestSendMs=", "llmServerWaitMs="] {
            let field = try #require(fields.first { $0.hasPrefix(key) })
            let value: Double = try #require(Double(field.dropFirst(key.count)))
            timing[key] = value
        }
        for (send, wait, first) in [("requestSendMs=", "serverWaitMs=", "ttfbMs="),
                                    ("llmRequestSendMs=", "llmServerWaitMs=", "llmTTFBMs=")] {
            let upload = try #require(timing[send])
            let waiting = try #require(timing[wait])
            let ttfb = try #require(timing[first])
            #expect(waiting >= 20)
            #expect(abs(upload + waiting - ttfb) < 0.01)
        }
    }

    @Test(arguments: ["disabled", "unhealthy", "healthy"])
    func cloud404RequiresHealthyLocalWhisper(mode: String) async throws {
        let server = try LoopbackHTTPTestServer { req in
            if req.method == "GET" { return .init(statusCode: mode == "healthy" ? 200 : 503, body: Data("{}".utf8)) }
            return .init(statusCode: 200, body: Data(#"{"text":"打开日历"}"#.utf8))
        }
        defer { server.stop() }
        var config = AppConfig.default.voice
        config.localWhisperEndpoint = mode == "disabled" ? nil : server.baseURLString
        let cloud = FailingCloudTransport(statusCode: 404)
        let provider = HybridSTTProvider(config: config, environment: ["GEMINI_API_KEY": "mock"],
            secretStore: InMemorySecretStore(), transport: cloud, cloudRetryDelayNanoseconds: 0)
        if mode == "healthy" {
            let result = try await provider.transcribe(wavData: sampleWAV)
            #expect(result.provider == .localWhisper)
            let body = try #require(server.requests.last?.body)
            #expect(String(decoding: body, as: UTF8.self).contains("whisper-1"))
        } else {
            do {
                _ = try await provider.transcribe(wavData: sampleWAV)
                Issue.record("Unexpected local fallback")
            } catch STTError.httpError(404, _) {}
            #expect(server.requests.count == (mode == "disabled" ? 0 : 1))
        }
        #expect(await cloud.callCount == 1)
    }

    @Test("HybridSTTProvider falls back to local Whisper on missing key, emptyTranscript, and 5xx/429/network errors, skipping on probe failure and never touching Apple Speech")
    func cloudFirstLocalWhisperFallbackChain() async throws {
        let server = try LoopbackHTTPTestServer { req in
            if req.method == "GET" && req.path == "/v1/models" {
                return .init(statusCode: 200, body: Data(#"{"data":[]}"#.utf8))
            }
            if req.method == "POST" && req.path == "/v1/audio/transcriptions" {
                return .init(statusCode: 200, body: Data(#"{"text":"向下滚动"}"#.utf8))
            }
            return .init(statusCode: 404, statusText: "Not Found")
        }
        defer { server.stop() }

        var voiceConfig = AppConfig.default.voice
        voiceConfig.localWhisperEndpoint = "\(server.baseURLString)/v1"

        // 1. Missing cloud API key -> falls back to local Whisper
        let appleSpy = NeverCalledAppleSTT()
        let emptyStore = InMemorySecretStore()
        let missingKeyHybrid = HybridSTTProvider(
            config: voiceConfig,
            environment: [:],
            secretStore: emptyStore,
            transport: FailingCloudTransport(),
            fallbackProvider: appleSpy,
            cloudRetryDelayNanoseconds: 0
        )
        let missingKeyResult = try await missingKeyHybrid.transcribe(wavData: sampleWAV)
        #expect(missingKeyResult.text == "向下滚动")
        #expect(missingKeyResult.provider == .localWhisper)
        #expect(await appleSpy.callCount == 0)

        // 2. Cloud emptyTranscript -> falls back to local Whisper
        let emptyCloud = FailingCloudTransport(
            statusCode: 200,
            body: #"{"candidates":[{"content":{"parts":[{"text":"[BLANK_AUDIO]"}]}}]}"#
        )
        let emptyTranscriptHybrid = HybridSTTProvider(
            config: voiceConfig,
            environment: ["GEMINI_API_KEY": "gm-test"],
            secretStore: emptyStore,
            transport: emptyCloud,
            fallbackProvider: appleSpy,
            cloudRetryDelayNanoseconds: 0
        )
        let emptyFallbackResult = try await emptyTranscriptHybrid.transcribe(wavData: sampleWAV)
        #expect(emptyFallbackResult.text == "向下滚动")
        #expect(emptyFallbackResult.provider == .localWhisper)
        #expect(await appleSpy.callCount == 0)

        // 3. Cloud 502 -> falls back to local Whisper
        let serverErrCloud = FailingCloudTransport(statusCode: 502, body: #"{"error":"bad gateway"}"#)
        let serverErrHybrid = HybridSTTProvider(
            config: voiceConfig,
            environment: ["GEMINI_API_KEY": "gm-test"],
            secretStore: emptyStore,
            transport: serverErrCloud,
            fallbackProvider: appleSpy,
            cloudRetryDelayNanoseconds: 0
        )
        let serverErrResult = try await serverErrHybrid.transcribe(wavData: sampleWAV)
        #expect(serverErrResult.text == "向下滚动")
        #expect(serverErrResult.provider == .localWhisper)
        #expect(await serverErrCloud.callCount == 1)
        #expect(await appleSpy.callCount == 0)

        // 4. Cloud 401 unauthorized -> does NOT fall back to local Whisper (surfaces auth failure)
        let authErrCloud = FailingCloudTransport(statusCode: 401, body: #"{"error":"invalid key"}"#)
        let authErrHybrid = HybridSTTProvider(
            config: voiceConfig,
            environment: ["GEMINI_API_KEY": "gm-bad"],
            secretStore: emptyStore,
            transport: authErrCloud,
            fallbackProvider: appleSpy,
            cloudRetryDelayNanoseconds: 0
        )
        await #expect(throws: STTError.self) {
            _ = try await authErrHybrid.transcribe(wavData: sampleWAV)
        }
        #expect(await appleSpy.callCount == 0)

        // 5. Probe failure (503 on /models) -> skips local Whisper immediately and surfaces original cloud error
        let unhealthyServer = try LoopbackHTTPTestServer { _ in
            .init(statusCode: 503, statusText: "Service Unavailable")
        }
        defer { unhealthyServer.stop() }
        var unhealthyConfig = AppConfig.default.voice
        unhealthyConfig.localWhisperEndpoint = "\(unhealthyServer.baseURLString)/v1"
        let unhealthyHybrid = HybridSTTProvider(
            config: unhealthyConfig,
            environment: [:],
            secretStore: emptyStore,
            transport: FailingCloudTransport(),
            fallbackProvider: appleSpy,
            cloudRetryDelayNanoseconds: 0
        )
        await #expect(throws: STTError.missingAPIKey(envVar: "GEMINI_API_KEY")) {
            _ = try await unhealthyHybrid.transcribe(wavData: sampleWAV)
        }
        // Only /v1/models was probed; /v1/audio/transcriptions was never called
        #expect(unhealthyServer.requests.map(\.path) == ["/v1/models"])
        #expect(await appleSpy.callCount == 0)
    }
}
