import CoreGraphics
import Foundation
import Testing
@testable import AeroClick

@MainActor
private final class FastPathMockOverlaySink: OverlayActionSink {
    var captions: [String] = []
    func point(to localPoint: CGPoint, on display: DisplayBounds) {}
    func showBox(_ localRect: CGRect, label: String?) {}
    func showArrow(from start: CGPoint, to end: CGPoint) {}
    func showCaption(_ text: String, anchor: CGPoint, on display: DisplayBounds) {
        captions.append(text)
    }
}

private final class FastPathMockLauncher: WorkspaceAppLaunching, @unchecked Sendable {
    var openedApps: [String] = []
    var openedURLs: [URL] = []
    var shouldFailAppLaunch = false

    func openApp(nameOrBundleId: String) throws -> String {
        if shouldFailAppLaunch {
            throw ActionExecutionError.appLaunchFailed(nameOrBundleId)
        }
        openedApps.append(nameOrBundleId)
        return AppAliasResolver.resolve(nameOrBundleId).displayName
    }

    func openURL(_ url: URL) throws {
        openedURLs.append(url)
    }
}

private final class FastPathMockInputDriver: SystemInputDriver, @unchecked Sendable {
    var clicks: [CGPoint] = []
    func click(at axPoint: CGPoint, button: MouseButton) throws { clicks.append(axPoint) }
    func doubleClick(at axPoint: CGPoint) throws {}
    func typeText(_ text: String) throws {}
    func hotkey(key: String, modifiers: [KeyModifier]) throws {}
    func scroll(at axPoint: CGPoint?, deltaX: Int32, deltaY: Int32) throws {}
    func sleep(milliseconds: Int) async {}
}

@Suite("LocalFastPath & AppLaunching")
struct LocalFastPathTests {
    private let display = DisplayBounds(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
        primaryScreenHeight: 900,
        safeTopInset: 37
    )

    @Test("Matches Chinese, English, and Japanese single-step open-app commands at 0 tokens")
    func matchesOpenAppIntents() {
        let wechat = LocalFastPath.match("打开微信")
        #expect(wechat?.action == .openApp(nameOrBundleId: "微信"))
        #expect(wechat?.hudSummary == "✓ 已打开 微信")

        let politeWechat = LocalFastPath.match("  帮我请打开一下微信！ ")
        #expect(politeWechat?.action == .openApp(nameOrBundleId: "微信"))

        let browser = LocalFastPath.match("启动浏览器")
        #expect(browser?.action == .openApp(nameOrBundleId: "浏览器"))

        let finder = LocalFastPath.match("切换到访达")
        #expect(finder?.action == .openApp(nameOrBundleId: "访达"))

        let enSafari = LocalFastPath.match("Please open Safari.")
        #expect(enSafari?.action == .openApp(nameOrBundleId: "Safari"))

        let enLaunch = LocalFastPath.match("launch Google Chrome")
        #expect(enLaunch?.action == .openApp(nameOrBundleId: "Google Chrome"))

        let jaOpen = LocalFastPath.match("WeChatを開いて")
        #expect(jaOpen?.action == .openApp(nameOrBundleId: "WeChat"))
    }

    @Test func quitRequiresAnAppTarget() {
        #expect(LocalFastPath.match("关闭计算器。")?.action == .quitApp("计算器"))
        #expect(LocalFastPath.match("Quit Safari")?.action == .quitApp("Safari"))
        #expect(LocalCommandRouter.match("退出 Figma", isApplication: { $0 == "Figma" })?.action == .quitApp("Figma"))
        for command in ["关闭蓝牙", "关闭当前标签页", "关闭计算器然后打开微信", "close window", "exit full screen"] {
            #expect(LocalFastPath.match(command) == nil)
        }
    }

    @Test("Matches URL and well-known website commands locally")
    func matchesOpenURLIntents() {
        let github = LocalFastPath.match("打开 github.com")
        #expect(github?.action == .openURL(url: "https://github.com"))

        let fullURL = LocalFastPath.match("open https://swift.org/documentation")
        #expect(fullURL?.action == .openURL(url: "https://swift.org/documentation"))

        let bilibili = LocalFastPath.match("打开B站")
        #expect(bilibili?.action == .openURL(url: "https://www.bilibili.com"))
    }

    @Test("Rejects multi-step, empty, or screen-interaction commands so LLM handles them")
    func rejectsComplexAndNonFastPathCommands() {
        #expect(LocalFastPath.match("") == nil)
        #expect(LocalFastPath.match("   ") == nil)
        #expect(LocalFastPath.match("点击发送按钮") == nil)
        #expect(LocalFastPath.match("打开微信给张三发消息") == nil)
        #expect(LocalFastPath.match("打开微信并搜索文件传输助手") == nil)
        #expect(LocalFastPath.match("open Safari and search Swift 6") == nil)
        #expect(LocalFastPath.match("打开浏览器然后查天气") == nil)
    }

    @Test("AppAliasResolver maps common zh/en app aliases to canonical bundle IDs and fallback names")
    func resolvesCommonAppAliases() {
        let wechat = AppAliasResolver.resolve("微信")
        #expect(wechat.bundleIdentifiers.contains("com.tencent.xinWeChat"))
        #expect(wechat.appNames.contains("WeChat"))

        let browser = AppAliasResolver.resolve("浏览器")
        #expect(browser.bundleIdentifiers.contains("com.google.Chrome"))
        #expect(browser.appNames.contains("Google Chrome"))
        #expect(browser.appNames.contains("Safari"))

        let finder = AppAliasResolver.resolve("访达")
        #expect(finder.bundleIdentifiers.contains("com.apple.finder"))
        #expect(finder.appNames.contains("Finder"))

        let directBundle = AppAliasResolver.resolve("com.apple.Notes")
        #expect(directBundle.bundleIdentifiers == ["com.apple.Notes"])

        let custom = AppAliasResolver.resolve("MyCustomTool")
        #expect(custom.appNames == ["MyCustomTool"])
    }

    @Test("ActionExecutor executes openApp and openURL in execute mode, downgrades in guideOnly, and rejects unsafe URLs")
    @MainActor
    func executesOpenAppAndOpenURL() async throws {
        let overlay = FastPathMockOverlaySink()
        let driver = FastPathMockInputDriver()
        let launcher = FastPathMockLauncher()
        let executor = ActionExecutor(overlay: overlay, inputDriver: driver, appLauncher: launcher)
        var state = AssistantStateMachine(phase: .idle, safetyMode: .execute)

        let outcome = try await executor.execute(
            [
                .openApp(nameOrBundleId: "微信"),
                .openURL(url: "github.com"),
            ],
            on: display,
            stateMachine: &state
        )
        #expect(launcher.openedApps == ["微信"])
        #expect(launcher.openedURLs == [URL(string: "https://github.com")!])
        #expect(state.phase == .idle)
        if case let .completed(executed, downgraded) = outcome {
            #expect(executed == 2)
            #expect(downgraded == 0)
        } else {
            Issue.record("Expected .completed, got \(outcome)")
        }

        // Reject unsafe URL scheme
        await #expect(throws: ActionExecutionError.invalidURL("javascript:alert(1)")) {
            _ = try await executor.execute(
                [.openURL(url: "javascript:alert(1)")],
                on: display,
                stateMachine: &state
            )
        }

        // GuideOnly mode downgrades without launching
        var guideState = AssistantStateMachine(phase: .idle, safetyMode: .guideOnly)
        let guideOutcome = try await executor.execute(
            [.openApp(nameOrBundleId: "Safari")],
            on: display,
            stateMachine: &guideState
        )
        #expect(launcher.openedApps.count == 1)
        if case let .completed(executed, downgraded) = guideOutcome {
            #expect(executed == 1)
            #expect(downgraded == 1)
        } else {
            Issue.record("Expected downgraded .completed in guideOnly mode")
        }
    }

    @Test("Execute mode gates destructive and payment element clicks automatically even without explicit highRisk flag")
    @MainActor
    func gatesDestructiveAndPaymentClicks() async throws {
        let payElement = SoMElement(
            id: 7,
            kind: .btn,
            label: "确认付款",
            source: .ax,
            axFrame: CGRect(x: 500, y: 400, width: 120, height: 40),
            axCenter: CGPoint(x: 560, y: 420),
            normalizedFrame: NormalizedRect(x: 347, y: 444, width: 83, height: 44),
            normalizedCenter: NormalizedPoint(x: 389, y: 467)
        )
        let safeElement = SoMElement(
            id: 8,
            kind: .btn,
            label: "详情",
            source: .ax,
            axFrame: CGRect(x: 700, y: 400, width: 80, height: 40),
            axCenter: CGPoint(x: 740, y: 420),
            normalizedFrame: NormalizedRect(x: 486, y: 444, width: 56, height: 44),
            normalizedCenter: NormalizedPoint(x: 514, y: 467)
        )

        let overlay = FastPathMockOverlaySink()
        let driver = FastPathMockInputDriver()
        let executor = ActionExecutor(
            overlay: overlay,
            inputDriver: driver,
            elementMap: SoMElementMap(elements: [payElement, safeElement])
        )
        var state = AssistantStateMachine(phase: .idle, safetyMode: .execute)

        // Safe click executes directly
        let safeOutcome = try await executor.clickElement(id: 8, on: display, stateMachine: &state)
        #expect(driver.clicks == [safeElement.axCenter])
        if case .completed = safeOutcome {} else { Issue.record("Expected safe click to execute directly") }

        // Payment click gates for confirmation
        let payOutcome = try await executor.clickElement(id: 7, on: display, stateMachine: &state)
        #expect(driver.clicks.count == 1)
        #expect(state.phase == .confirming)
        if case let .awaitingConfirmation(_, pending, reason) = payOutcome {
            #expect(pending.count == 1)
            #expect(reason.contains("确认付款"))
        } else {
            Issue.record("Expected .awaitingConfirmation for payment button, got \(payOutcome)")
        }
    }

    @Test("Strips colloquial Chinese target modifiers so '打开我电脑当中的 Muse' cleanly extracts 'Muse'")
    func stripsColloquialTargetModifiers() {
        #expect(LocalFastPath.match("打开我电脑当中的 Muse")?.action == .openApp(nameOrBundleId: "Muse"))
        #expect(LocalFastPath.match("打开我电脑当中的Muse")?.action == .openApp(nameOrBundleId: "Muse"))
        #expect(LocalFastPath.match("帮我打开一下我电脑里的那个 Muse")?.action == .openApp(nameOrBundleId: "Muse"))
        #expect(LocalFastPath.match("请麻烦打开电脑上的 Safari")?.action == .openApp(nameOrBundleId: "Safari"))
        #expect(LocalFastPath.match("打开我电脑上的微信应用")?.action == .openApp(nameOrBundleId: "微信"))
        #expect(LocalFastPath.match("打开本机的终端")?.action == .openApp(nameOrBundleId: "终端"))
        #expect(LocalFastPath.match("打开电脑里的那个 Cursor 软件")?.action == .openApp(nameOrBundleId: "Cursor"))
    }

    @Test("Rejects web-intent phrases without explicit URL so downstream planner handles them instead of openApp")
    func rejectsWebIntentWithoutExplicitURL() {
        let webPhrases = [
            "打开 ChatGPT 的官网",
            "打开 OpenAI 官方网站",
            "打开官网",
            "打开新闻网站",
            "打开网页 ChatGPT",
            "打开微信网页版",
            "打开公司主页",
            "打开文档首页",
            "打开下载页面",
        ]
        for phrase in webPhrases {
            #expect(LocalFastPath.match(phrase) == nil, "Expected web-intent phrase to bypass local openApp: \(phrase)")
        }

        // Explicit URLs with a leading web modifier still resolve safely to openURL
        #expect(LocalFastPath.match("打开网页 github.com")?.action == .openURL(url: "https://github.com"))
        #expect(LocalFastPath.match("打开网站 https://openai.com")?.action == .openURL(url: "https://openai.com"))
    }
}

extension LocalFastPathTests {
    @Test func browserSearchAndScope() {
        for prefix in ["搜", "搜一下", "搜索", "查一下", "帮我查"] {
            #expect(LocalFastPath.match(prefix + " 中 C++&x=#")?.action ==
                .openURL(url: "https://www.google.com/search?q=%E4%B8%AD%20C%2B%2B%26x%3D%23"))
        }
        for command in ["在微信搜甲", "在文档里查一下甲", "搜索当前页面内容", "搜页面内甲", "页内搜甲",
                        "搜设置里的声音", "查一下文件里的甲", "帮我查本地文件", "搜索在微信里的甲", "搜一下"] {
            #expect(LocalFastPath.match(command) == nil)
            #expect(AppAdapter.match(transcript: command, activeBundleIdentifier: "com.apple.Safari") == nil)
        }
        #expect(LocalFastPath.match("搜索测试", searchEngine: "baidu")?.searchURL?.host == "www.baidu.com")
        #expect(LocalFastPath.match("搜索 C++", searchEngine: "https://example.org/find?q={query}")?.searchURL?.absoluteString ==
                "https://example.org/find?q=C%2B%2B")
        #expect(LocalFastPath.match("搜索测试", searchEngine: "https://{query}.example.org/") == nil)
        for (alias, id) in [("微软浏览器", "com.microsoft.edgemac"), ("苹果终端", "com.apple.Terminal"),
                            ("扣扣", "com.tencent.qq"), ("代码编辑器", "com.microsoft.VSCode")] {
            #expect(AppAliasResolver.resolve(alias).bundleIdentifiers.contains(id))
            for verb in ["回到", "切到", "打开"] {
                #expect(LocalFastPath.match(verb + alias)?.action == .openApp(nameOrBundleId: alias))
            }
        }
    }
}
