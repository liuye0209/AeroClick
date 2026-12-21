import CoreGraphics
import Testing
@testable import AeroClick

@Suite("PerceptionCompiler")
struct PerceptionCompilerTests {
    private let display = DisplayBounds(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
        primaryScreenHeight: 900,
        safeTopInset: 37
    )

    @Test("Fuses AX and Vision OCR into deduplicated compact SoM manifest without leaking pixel coordinates")
    func fusesAXAndOCRIntoCompactSoMManifest() {
        let windowFrame = CGRect(x: 100, y: 100, width: 1000, height: 700)
        let rawRoot = AXRawNode(
            role: "AXWindow",
            title: "WeChat",
            frame: windowFrame,
            children: [
                // Labeled AX button that also has overlapping OCR text ("发送") -> must deduplicate into 1 fused btn
                AXRawNode(
                    role: "AXButton",
                    title: "发送",
                    frame: CGRect(x: 860, y: 700, width: 90, height: 36)
                ),
                // Unlabeled AX button overlapping OCR text ("设置") -> must enrich label from OCR into 1 fused btn
                AXRawNode(
                    role: "AXButton",
                    title: nil,
                    frame: CGRect(x: 120, y: 140, width: 80, height: 34)
                ),
                // Offscreen hidden control -> must be filtered out
                AXRawNode(
                    role: "AXButton",
                    title: "Offscreen",
                    frame: CGRect(x: 1600, y: 200, width: 80, height: 30)
                ),
            ]
        )

        let ocrResult = VisionOCRResult(
            lines: [
                // Duplicate of labeled AX button "发送"
                makeOCRLine(text: "发送", axRect: CGRect(x: 872, y: 706, width: 64, height: 22)),
                // Enriches unlabeled AX button at (120, 140)
                makeOCRLine(text: "设置", axRect: CGRect(x: 132, y: 146, width: 54, height: 22)),
                // Standalone OCR contact row (not exposed by AX)
                makeOCRLine(text: "张三", axRect: CGRect(x: 140, y: 260, width: 120, height: 28)),
            ],
            elapsedMilliseconds: 42.5,
            imagePixelWidth: 1000,
            imagePixelHeight: 700
        )

        let compiled = PerceptionCompiler.compile(
            appName: "WeChat",
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "WeChat",
            windowAXFrame: windowFrame,
            rawRoot: rawRoot,
            ocrResult: ocrResult,
            display: display
        )

        #expect(compiled.fusedElementCount == 3)
        #expect(compiled.axNodeCount == 2)
        #expect(compiled.ocrLineCount == 3)
        #expect(abs(compiled.ocrElapsedMilliseconds - 42.5) < 0.001)
        #expect(compiled.estimatedTokens > 0)

        let elements = compiled.elementMap.elements
        #expect(elements.map(\.id) == [1, 2, 3])
        #expect(elements[0].kind == .btn)
        #expect(elements[0].label == "设置")
        #expect(elements[0].source == .fused)
        #expect(elements[2].kind == .text)
        #expect(elements[2].label == "张三")
        #expect(elements[2].source == .ocr)
        #expect(elements[1].kind == .btn)
        #expect(elements[1].label == "发送")
        #expect(elements[1].source == .fused)

        // Local map stores exact AX screen centers
        #expect(compiled.elementMap.axCenter(for: 1) == CGPoint(x: 160, y: 157))
        #expect(compiled.elementMap.axCenter(for: 3) == CGPoint(x: 200, y: 274))
        #expect(compiled.elementMap.axCenter(for: 2) == CGPoint(x: 905, y: 718))
        #expect(compiled.elementMap.axCenter(for: 99) == nil)

        #expect(compiled.manifest == #"[1] btn "设置" enabled=true layer=main | [2] btn "发送" enabled=true layer=main | [3] text "张三" enabled=true layer=main"#)
        #expect(!compiled.manifest.contains("905"))
        #expect(!compiled.manifest.contains("718"))
    }

    @Test("Compiles cleanly from Vision OCR alone when AX times out or returns nil")
    func compilesOCRWhenAXUnavailable() {
        let windowFrame = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let ocrResult = VisionOCRResult(
            lines: [
                makeOCRLine(text: "Inbox", axRect: CGRect(x: 40, y: 80, width: 90, height: 24)),
                makeOCRLine(text: "こんにちは", axRect: CGRect(x: 40, y: 160, width: 140, height: 26)),
            ],
            elapsedMilliseconds: 31.0,
            imagePixelWidth: 1200,
            imagePixelHeight: 800
        )

        let compiled = PerceptionCompiler.compile(
            appName: "CanvasApp",
            bundleIdentifier: "com.example.canvas",
            windowTitle: nil,
            windowAXFrame: windowFrame,
            rawRoot: nil,
            ocrResult: ocrResult,
            display: display,
            axTimedOutOrUnavailable: true
        )

        #expect(compiled.axTimedOutOrUnavailable)
        #expect(compiled.axNodeCount == 0)
        #expect(compiled.fusedElementCount == 2)
        #expect(compiled.manifest == #"[1] text "Inbox" enabled=true layer=main | [2] text "こんにちは" enabled=true layer=main"#)
        #expect(compiled.elementMap.fuzzyFind(text: "inbox")?.id == 1)
        #expect(compiled.elementMap.fuzzyFind(text: "こんにち")?.id == 2)
        #expect(compiled.elementMap.fuzzyFind(text: "missing") == nil)
    }

    @Test("An empty AX and OCR snapshot always blocks blind input")
    func emptyPerceptionIsUnsafe() {
        let snapshot = PerceptionCompiler.compile(
            appName: "Mock", bundleIdentifier: nil, windowTitle: nil, windowAXFrame: nil,
            rawRoot: nil, ocrResult: .empty, display: display, axTimedOutOrUnavailable: true
        )
        #expect(snapshot.perceptionError != nil)
    }

    @Test("Enforces maxElements cap and filters out empty OCR lines")
    func enforcesMaxElementsCap() {
        let windowFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        var ocrLines: [VisionOCRLine] = []
        for i in 1...80 {
            let x = CGFloat(20 + (i % 4) * 300)
            let y = CGFloat(20 + (i / 4) * 36)
            ocrLines.append(
                makeOCRLine(
                    text: "Row \(i)",
                    axRect: CGRect(x: x, y: y, width: 120, height: 24)
                )
            )
        }
        ocrLines.append(makeOCRLine(text: "   ", axRect: CGRect(x: 50, y: 50, width: 40, height: 20)))

        let compiled = PerceptionCompiler.compile(
            appName: "TableApp",
            bundleIdentifier: nil,
            windowTitle: "BigList",
            windowAXFrame: windowFrame,
            rawRoot: nil,
            ocrResult: VisionOCRResult(
                lines: ocrLines,
                elapsedMilliseconds: 55,
                imagePixelWidth: 1440,
                imagePixelHeight: 900
            ),
            display: display,
            policy: PerceptionCompilerPolicy(maxElements: 35)
        )

        #expect(compiled.fusedElementCount == 35)
        #expect(compiled.elementMap.elements.first?.id == 1)
        #expect(compiled.elementMap.elements.last?.id == 35)
    }

    @Test("Blocks AXSecureTextField, overlapping password OCR, and OTP verification codes from SoM manifest")
    func blocksSecureFieldsAndOTPFromSoMManifest() {
        let windowFrame = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let passwordRect = CGRect(x: 200, y: 200, width: 260, height: 36)
        let rawRoot = AXRawNode(
            role: "AXWindow",
            title: "Sign In",
            frame: windowFrame,
            children: [
                AXRawNode(
                    role: "AXSecureTextField",
                    title: "密码",
                    value: "MyTopSecretPass",
                    frame: passwordRect
                ),
                AXRawNode(
                    role: "AXButton",
                    title: "登录",
                    frame: CGRect(x: 200, y: 300, width: 100, height: 36)
                ),
            ]
        )

        let ocrResult = VisionOCRResult(
            lines: [
                // Overlapping secure text field -> must be redacted
                makeOCRLine(text: "MyTopSecretPass", axRect: CGRect(x: 210, y: 206, width: 180, height: 22)),
                // Standalone OTP message -> must be redacted
                makeOCRLine(text: "验证码：839201", axRect: CGRect(x: 200, y: 400, width: 180, height: 24)),
                makeOCRLine(text: "482 910", axRect: CGRect(x: 200, y: 450, width: 100, height: 24)),
                // Safe normal UI text -> kept
                makeOCRLine(text: "忘记账号", axRect: CGRect(x: 200, y: 500, width: 100, height: 24)),
            ],
            elapsedMilliseconds: 20,
            imagePixelWidth: 1200,
            imagePixelHeight: 800
        )

        let compiled = PerceptionCompiler.compile(
            appName: "LoginApp",
            bundleIdentifier: "com.example.login",
            windowTitle: "Sign In",
            windowAXFrame: windowFrame,
            rawRoot: rawRoot,
            ocrResult: ocrResult,
            display: display
        )

        #expect(compiled.manifest.contains("登录"))
        #expect(compiled.manifest.contains("忘记账号"))
        #expect(!compiled.manifest.contains("MyTopSecretPass"))
        #expect(!compiled.manifest.contains("密码"))
        #expect(!compiled.manifest.contains("839201"))
        #expect(!compiled.manifest.contains("482 910"))
    }

    private func makeOCRLine(text: String, axRect: CGRect) -> VisionOCRLine {
        let centerNorm = CoordinateMapper.axToNormalized(CGPoint(x: axRect.midX, y: axRect.midY), on: display)
        let tl = CoordinateMapper.axToNormalized(CGPoint(x: axRect.minX, y: axRect.minY), on: display)
        let br = CoordinateMapper.axToNormalized(CGPoint(x: axRect.maxX, y: axRect.maxY), on: display)
        return VisionOCRLine(
            text: text,
            confidence: 0.95,
            boundingBoxAX: axRect,
            normalizedFrame: NormalizedRect(
                x: tl.x,
                y: tl.y,
                width: max(0, br.x - tl.x),
                height: max(0, br.y - tl.y)
            ).clamped(),
            normalizedCenter: centerNorm
        )
    }
}

extension PerceptionCompilerTests {
    @Test func rejectsStandaloneOTPAndRanksChineseSubstring() {
        #expect(SensitiveContentFilter.isSensitiveText("839201"))
        #expect(SensitiveContentFilter.isSensitiveText("验证码 AB19XZ"))
        let words = ["取消操作", "保存文档"]
        let ranked = ElementRanker.rank(words, intent: "请点击保存按钮") { ("main", true, true, $0, nil) }
        #expect(ranked.first == "保存文档")
    }

    @Test func ranksAndPagesSafeElements() throws {
        let box = CGRect(x: 20, y: 20, width: 60, height: 30)
        let tools = (0..<448).map { AXRawNode(role: "AXButton", title: "tool\($0)", frame: box.offsetBy(dx: CGFloat($0 % 20) * 65, dy: CGFloat($0 / 20) * 34)) }
        let root = AXRawNode(role: "AXWindow", frame: display.frame, children: [
            AXRawNode(role: "AXSecureTextField", title: "hidden", frame: box),
            AXRawNode(role: "AXTextField", title: "OTP", value: "hidden", frame: box),
            AXRawNode(role: "AXToolbar", frame: box, children: tools),
            AXRawNode(role: "AXButton", title: "保存", frame: box),
            AXRawNode(role: "AXSheet", frame: box, children: [
                AXRawNode(role: "AXCheckBox", title: "选项", value: "1", frame: box, isEnabled: false)])
        ])
        let screen = PerceptionCompiler.compile(appName: "Test", bundleIdentifier: "app", windowTitle: nil,
            windowAXFrame: display.frame, rawRoot: root, ocrResult: .empty, display: display, windowID: 3, frameHash: 4)
        #expect(screen.axNodeCount == 450)
        #expect(screen.manifest.contains("shown=60 total=450 omitted=390 overflowPages=7"))
        #expect(screen.manifest.contains("value=\"1\" enabled=false layer=sheet"))
        #expect(screen.elementMap.elements.prefix(2).map(\.label) == ["选项","保存"])
        let page = try #require(screen.page(2, bundle: "app", window: 3, hash: 4))
        #expect(page.elementMap.elements.first?.id == 61)
        #expect(screen.page(2, bundle: "app", window: 2, hash: 4) == nil)
        #expect(screen.page(2, bundle: "app", window: 3, hash: 5) == nil)
        #expect(screen.page(2, bundle: "other", window: 3, hash: 4) == nil)
        #expect(screen.ranked(for: "点击tool447").manifest.contains("\"tool447\""))
        let plan = try TaskPlan.parse(#"{"status":"continue","actions":[{"action":"listMoreElements","page":2}]}"#)
        #expect(plan.morePage == 2)
    }
}
