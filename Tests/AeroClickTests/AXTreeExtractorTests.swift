import CoreGraphics
import Foundation
import Testing
@testable import AeroClick

@Suite("AXTreeExtractor")
struct AXTreeExtractorTests {
    private let display = DisplayBounds(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
        primaryScreenHeight: 900,
        safeTopInset: 37
    )

    @Test("Compresses interactive controls into indexed 0..1000 format and filters invisible, zero-size, and pure containers")
    func compressesAndFiltersNodes() {
        let rawTree = AXRawNode(
            role: "AXWindow",
            title: "Main Window",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            children: [
                AXRawNode(
                    role: "AXGroup",
                    frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                    children: [
                        AXRawNode(
                            role: "AXButton",
                            title: "Send",
                            frame: CGRect(x: 670, y: 425, width: 100, height: 50)
                        ),
                        AXRawNode(
                            role: "AXButton",
                            title: "Hidden",
                            frame: CGRect(x: 100, y: 100, width: 80, height: 30),
                            isHidden: true
                        ),
                        AXRawNode(
                            role: "AXTextField",
                            title: "ZeroSize",
                            frame: CGRect(x: 200, y: 200, width: 0, height: 24)
                        ),
                        AXRawNode(
                            role: "AXTextField",
                            title: "Search",
                            frame: CGRect(x: 100, y: 80, width: 200, height: 40)
                        ),
                    ]
                ),
            ]
        )

        let snapshot = AXTreeExtractor.buildSnapshot(
            from: rawTree,
            appName: "Safari",
            windowTitle: "Main Window",
            display: display
        )

        #expect(snapshot.nodes.count == 2)
        #expect(snapshot.nodes[0].id == 1)
        #expect(snapshot.nodes[0].role == "Button")
        #expect(snapshot.nodes[0].title == "Send")
        #expect(snapshot.nodes[0].center == NormalizedPoint(x: 500, y: 500))

        #expect(snapshot.nodes[1].id == 2)
        #expect(snapshot.nodes[1].role == "TextField")
        #expect(snapshot.nodes[1].title == "Search")
        // Center is (200, 100) on 1440x900 -> (138.89, 111.11) -> formatted ints (139,111)
        #expect(snapshot.compactText.contains("[1] Button \"Send\" (500,500)"))
        #expect(snapshot.compactText.contains("[2] TextField \"Search\" (139,111)"))
        #expect(!snapshot.compactText.contains("Hidden"))
        #expect(!snapshot.compactText.contains("ZeroSize"))
        #expect(!snapshot.compactText.contains("Group"))
        #expect(snapshot.estimatedTokens > 0)
    }

    @Test("Enforces maximum depth <= 12 and maximum nodes <= 120")
    func enforcesDepthAndNodeLimits() {
        // Build a 15-level deep chain ending in a button at depth 14 (must be pruned)
        var deepNode = AXRawNode(
            role: "AXButton",
            title: "TooDeep",
            frame: CGRect(x: 10, y: 10, width: 40, height: 20)
        )
        for _ in 0..<14 {
            deepNode = AXRawNode(
                role: "AXGroup",
                frame: CGRect(x: 0, y: 0, width: 500, height: 500),
                children: [deepNode]
            )
        }

        let shallowButtons = (1...140).map { idx in
            AXRawNode(
                role: "AXButton",
                title: "Btn\(idx)",
                frame: CGRect(x: Double(idx * 5), y: 20, width: 30, height: 20)
            )
        }

        let root = AXRawNode(
            role: "AXWindow",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            children: [deepNode] + shallowButtons
        )

        let snapshot = AXTreeExtractor.buildSnapshot(
            from: root,
            appName: "TestApp",
            windowTitle: "Stress",
            display: display
        )

        #expect(snapshot.nodes.count == AXTreeExtractor.defaultMaxNodes)
        #expect(snapshot.nodes.count == 120)
        #expect(!snapshot.nodes.contains(where: { $0.title == "TooDeep" }))
    }

    @Test("Enforces 0.15s AX messaging timeout and abandons stalled extraction in isolated serial worker")
    func enforcesTimeoutAndAbandonsSlowExtraction() async {
        #expect(abs(AXTreeExtractor.defaultMessagingTimeoutSeconds - 0.15) < 0.0001)

        let fastResult: String? = await AXExtractorRunner.runWithTimeout(timeoutSeconds: 0.15) {
            "ok"
        }
        #expect(fastResult == "ok")

        // A delayed timeout task must not race a fixed-duration worker sleep.
        let releaseWorker = DispatchSemaphore(value: 0)
        let timedOutResult: String? = await AXExtractorRunner.runWithTimeout(timeoutSeconds: 0.05) {
            _ = releaseWorker.wait(timeout: .now() + 3)
            return "too-late"
        }
        releaseWorker.signal()
        #expect(timedOutResult == nil)
    }

    @Test("Estimates tokens conservatively for ASCII and CJK text")
    func estimatesTokensForAsciiAndCJK() {
        #expect(AXTreeExtractor.estimateTokens(for: "") == 0)
        let asciiTokens = AXTreeExtractor.estimateTokens(for: "[1] Button \"Send Message\" (500,500)")
        #expect(asciiTokens >= 8 && asciiTokens <= 16)
        let cjkTokens = AXTreeExtractor.estimateTokens(for: "[1] Button \"立即发送消息\" (500,500)")
        #expect(cjkTokens >= asciiTokens - 2)
    }

    @Test("Empty or container-only tree produces zero nodes and zero-overhead compact text")
    func emptyContainerOnlyTree() {
        let root = AXRawNode(
            role: "AXWindow",
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            children: [
                AXRawNode(role: "AXGroup", frame: CGRect(x: 0, y: 0, width: 800, height: 600)),
                AXRawNode(role: "AXScrollArea", frame: CGRect(x: 0, y: 0, width: 800, height: 600)),
            ]
        )

        let snapshot = AXTreeExtractor.buildSnapshot(
            from: root,
            appName: "EmptyApp",
            windowTitle: nil,
            display: display
        )

        #expect(snapshot.nodes.isEmpty)
        #expect(snapshot.compactText.isEmpty)
        #expect(snapshot.estimatedTokens == 0)
    }

    @Test("Redacts AXSecureTextField, password inputs, and obvious OTP verification codes from AI context")
    func redactsSecureFieldsPasswordsAndOTPCodes() {
        let root = AXRawNode(
            role: "AXWindow",
            title: "Login",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            children: [
                AXRawNode(
                    role: "AXTextField",
                    title: "Username",
                    value: "alice@example.com",
                    frame: CGRect(x: 100, y: 100, width: 240, height: 36)
                ),
                AXRawNode(
                    role: "AXSecureTextField",
                    title: "Password",
                    value: "SuperSecret123!",
                    frame: CGRect(x: 100, y: 160, width: 240, height: 36)
                ),
                AXRawNode(
                    role: "AXTextField",
                    subrole: "AXSecureTextField",
                    title: "支付密码",
                    value: "654321",
                    frame: CGRect(x: 100, y: 220, width: 240, height: 36)
                ),
                AXRawNode(
                    role: "AXStaticText",
                    value: "您的短信验证码是 482910，5分钟内有效",
                    frame: CGRect(x: 100, y: 280, width: 320, height: 24)
                ),
                AXRawNode(
                    role: "AXButton",
                    title: "登录",
                    frame: CGRect(x: 100, y: 340, width: 120, height: 40)
                ),
            ]
        )

        let snapshot = AXTreeExtractor.buildSnapshot(
            from: root,
            appName: "AuthApp",
            windowTitle: "Login",
            display: display
        )

        #expect(snapshot.nodes.count == 2)
        #expect(snapshot.compactText.contains("Username"))
        #expect(snapshot.compactText.contains("登录"))
        #expect(!snapshot.compactText.contains("SuperSecret123!"))
        #expect(!snapshot.compactText.contains("Password"))
        #expect(!snapshot.compactText.contains("支付密码"))
        #expect(!snapshot.compactText.contains("654321"))
        #expect(!snapshot.compactText.contains("482910"))
        #expect(SensitiveContentFilter.isSensitiveText("Verification code: 739104"))
        #expect(SensitiveContentFilter.isSensitiveText("••••••"))
        #expect(!SensitiveContentFilter.isSensitiveText("发送消息"))
    }
}
