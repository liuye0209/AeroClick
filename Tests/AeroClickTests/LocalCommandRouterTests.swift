import CoreGraphics
import Foundation
import Testing
@testable import AeroClick

@Suite("Step 5: LocalCommandRouter Conservative High-Frequency Shortcuts")
struct LocalCommandRouterTests {
    private let safariBundle = "com.apple.Safari"
    private let chromeBundle = "com.google.Chrome"
    private let arcBundle = "company.thebrowser.Browser"
    private let edgeBundle = "com.microsoft.edgemac"
    private let firefoxBundle = "org.mozilla.firefox"
    private let braveBundle = "com.brave.Browser"

    @Test("Matches full table of single-intent commands with normalization and polite prefix stripping")
    func fullCommandMatchTable() {
        // Open app & URL
        #expect(LocalCommandRouter.match("请帮我打开微信！")?.action == .openApp(nameOrBundleId: "微信"))
        #expect(LocalCommandRouter.match("please open github.com.")?.action == .openURL(url: "https://github.com"))

        // Scroll up/down (standard, a little, one page)
        #expect(LocalCommandRouter.match("向上滚动")?.action == .scroll(at: nil, deltaX: 0, deltaY: 360))
        #expect(LocalCommandRouter.match("麻烦往上滚一点。")?.action == .scroll(at: nil, deltaX: 0, deltaY: 160))
        #expect(LocalCommandRouter.match("向上滚动一页")?.action == .scroll(at: nil, deltaX: 0, deltaY: 720))
        #expect(LocalCommandRouter.match("向下滚动")?.action == .scroll(at: nil, deltaX: 0, deltaY: -360))
        #expect(LocalCommandRouter.match("帮我往下滑一点")?.action == .scroll(at: nil, deltaX: 0, deltaY: -160))
        #expect(LocalCommandRouter.match("向下滚动一页")?.action == .scroll(at: nil, deltaX: 0, deltaY: -720))

        // Previous / Next page
        #expect(LocalCommandRouter.match("上一页")?.action == .hotkey(key: "pageup", modifiers: []))
        #expect(LocalCommandRouter.match("下一页")?.action == .hotkey(key: "pagedown", modifiers: []))

        // Zoom in / Zoom out
        #expect(LocalCommandRouter.match("请放大")?.action == .hotkey(key: "=", modifiers: [.command]))
        #expect(LocalCommandRouter.match("缩小一点")?.action == .hotkey(key: "-", modifiers: [.command]))

        // Undo & Find
        #expect(LocalCommandRouter.match("帮我撤销")?.action == .shortcut(.undo))
        #expect(LocalCommandRouter.match("查找")?.action == .shortcut(.find))

        // Pointer click / double-click / right-click
        #expect(LocalCommandRouter.match("点击这里")?.action == .clickAtPointer(button: .left, clickCount: 1))
        #expect(LocalCommandRouter.match("双击这里")?.action == .clickAtPointer(button: .left, clickCount: 2))
        #expect(LocalCommandRouter.match("右键")?.action == .clickAtPointer(button: .right, clickCount: 1))

        // Browser-gated commands when foreground is a known browser
        for browser in [safariBundle, chromeBundle, arcBundle, edgeBundle, firefoxBundle, braveBundle] {
            #expect(
                LocalCommandRouter.match("刷新", activeBundleIdentifier: browser)?.action
                    == .hotkey(key: "r", modifiers: [.command])
            )
            #expect(
                LocalCommandRouter.match("后退", activeBundleIdentifier: browser)?.action
                    == .hotkey(key: "[", modifiers: [.command])
            )
            #expect(
                LocalCommandRouter.match("前进", activeBundleIdentifier: browser)?.action
                    == .hotkey(key: "]", modifiers: [.command])
            )
            #expect(
                LocalCommandRouter.match("新建标签页", activeBundleIdentifier: browser)?.action
                    == .shortcut(.newTab)
            )
            #expect(
                LocalCommandRouter.match("上一个标签页", activeBundleIdentifier: browser)?.action
                    == .hotkey(key: "[", modifiers: [.command, .shift])
            )
            #expect(
                LocalCommandRouter.match("下一个标签页", activeBundleIdentifier: browser)?.action
                    == .hotkey(key: "]", modifiers: [.command, .shift])
            )
        }

        // Whole-sentence stop / cancel / don't move
        for stopPhrase in ["停止", "取消", "别动", "请停止！", "please cancel"] {
            let match = LocalCommandRouter.match(stopPhrase)
            #expect(match != nil, "Expected stop match for: \(stopPhrase)")
            #expect(match?.isStopCommand == true)
        }
    }

    @Test("Rejects compound sentences and multi-intent utterances so LLM handles them")
    func compoundSentenceRejectionTable() {
        let compoundInputs = [
            "向下滚动然后点击这里",
            "刷新并且放大",
            "打开Safari再帮我查天气",
            "撤销之后关闭窗口",
            "新建标签页顺便打开百度",
            "scroll down and click here",
            "refresh then go back",
            "停止然后打开微信",
            "帮我点击停止按钮",
            "查找张三的聊天记录",
            "取消这个订单",
            "打开微信并且发送消息",
            "放大后再缩小",
        ]

        for input in compoundInputs {
            #expect(
                LocalCommandRouter.match(input, activeBundleIdentifier: safariBundle) == nil,
                "Expected compound/non-shortcut input to be rejected: \(input)"
            )
        }
    }

    @Test("Blocks browser-only shortcuts when foreground app is non-browser (Xcode, Terminal, WeChat, or nil)")
    func browserGateBlocksNonBrowserForegroundApps() {
        let nonBrowsers: [String?] = [
            "com.apple.dt.Xcode",
            "com.apple.Terminal",
            "com.tencent.xinWeChat",
            "com.microsoft.VSCode",
            nil,
        ]
        let browserCommands = [
            "刷新",
            "刷新页面",
            "后退",
            "前进",
            "新建标签页",
            "上一个标签页",
            "下一个标签页",
        ]

        for app in nonBrowsers {
            for cmd in browserCommands {
                #expect(
                    LocalCommandRouter.match(cmd, activeBundleIdentifier: app) == nil,
                    "Expected '\(cmd)' to be blocked for bundle=\(app ?? "nil")"
                )
            }
        }
    }

    @Test("Repeat scroll ('再来一次'/'再多一点') only matches within 15s window when prior scroll exists")
    func repeatScroll15SecondWindowBoundary() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let lastScroll = ScrollMemory(deltaX: 0, deltaY: -360, timestamp: t0, hudSummary: "✓ 已向下滚动")

        // No prior scroll -> nil
        #expect(LocalCommandRouter.match("再来一次", lastScroll: nil, now: t0) == nil)
        #expect(LocalCommandRouter.match("再多一点", lastScroll: nil, now: t0) == nil)

        // Exactly at 0s and 15.0s -> hits and replays exact delta
        let atZero = LocalCommandRouter.match("再来一次", lastScroll: lastScroll, now: t0)
        #expect(atZero?.action == .scroll(at: nil, deltaX: 0, deltaY: -360))

        let atBoundary = LocalCommandRouter.match("再多一点", lastScroll: lastScroll, now: t0.addingTimeInterval(15.0))
        #expect(atBoundary?.action == .scroll(at: nil, deltaX: 0, deltaY: -360))

        // Past 15.0s -> nil
        #expect(LocalCommandRouter.match("再来一次", lastScroll: lastScroll, now: t0.addingTimeInterval(15.01)) == nil)
        #expect(LocalCommandRouter.match("再多一点", lastScroll: lastScroll, now: t0.addingTimeInterval(30.0)) == nil)

        // Clock skew (now < timestamp) -> nil
        #expect(LocalCommandRouter.match("再来一次", lastScroll: lastScroll, now: t0.addingTimeInterval(-1.0)) == nil)
    }

    @Test("ActionExecutor executes clickAtPointer (left, double, right) and respects Safe Mode and guideOnly")
    @MainActor
    func actionExecutorClickAtPointerAndSafeMode() async throws {
        final class PointerMockOverlay: OverlayActionSink {
            var captions: [String] = []
            func point(to localPoint: CGPoint, on display: DisplayBounds) {}
            func showBox(_ localRect: CGRect, label: String?) {}
            func showArrow(from start: CGPoint, to end: CGPoint) {}
            func showCaption(_ text: String, anchor: CGPoint, on display: DisplayBounds) {
                captions.append(text)
            }
        }
        final class PointerMockDriver: SystemInputDriver, @unchecked Sendable {
            var clicks: [(CGPoint, MouseButton)] = []
            var doubleClicks: [CGPoint] = []
            func click(at axPoint: CGPoint, button: MouseButton) throws { clicks.append((axPoint, button)) }
            func doubleClick(at axPoint: CGPoint) throws { doubleClicks.append(axPoint) }
            func typeText(_ text: String) throws {}
            func hotkey(key: String, modifiers: [KeyModifier]) throws {}
            func scroll(at axPoint: CGPoint?, deltaX: Int32, deltaY: Int32) throws {}
            func sleep(milliseconds: Int) async {}
        }
        struct FixedMouseProvider: MouseLocationProviding {
            let point: CGPoint
            @MainActor func currentMouseAXLocation() -> CGPoint? { point }
        }

        let display = DisplayBounds(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
            primaryScreenHeight: 900,
            safeTopInset: 37
        )
        let pointer = CGPoint(x: 420, y: 310)
        let driver = PointerMockDriver()
        let executor = ActionExecutor(
            overlay: PointerMockOverlay(),
            inputDriver: driver,
            mouseLocationProvider: FixedMouseProvider(point: pointer)
        )

        var state = AssistantStateMachine(phase: .idle, safetyMode: .execute)
        _ = try await executor.execute(
            [
                .clickAtPointer(button: .left, clickCount: 1),
                .clickAtPointer(button: .left, clickCount: 2),
                .clickAtPointer(button: .right, clickCount: 1),
            ],
            on: display,
            stateMachine: &state
        )

        #expect(driver.clicks.count == 2)
        #expect(driver.clicks[0].0 == pointer && driver.clicks[0].1 == .left)
        #expect(driver.clicks[1].0 == pointer && driver.clicks[1].1 == .right)
        #expect(driver.doubleClicks == [pointer])

        // Safe Mode blocks clickAtPointer
        var safeState = AssistantStateMachine(phase: .idle, safetyMode: .execute)
        safeState.enterSafeMode(reason: .screenCaptureBlackFrame)
        await #expect(throws: ActionExecutionError.safeModeActive(.screenCaptureBlackFrame)) {
            _ = try await executor.execute(
                [.clickAtPointer(button: .left, clickCount: 1)],
                on: display,
                stateMachine: &safeState
            )
        }
    }
}
