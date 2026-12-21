import Foundation

public struct AppAliasResolution: Sendable, Equatable {
    public let displayName: String
    public let bundleIdentifiers: [String]
    public let appNames: [String]

    public init(displayName: String, bundleIdentifiers: [String], appNames: [String]) {
        self.displayName = displayName
        self.bundleIdentifiers = bundleIdentifiers
        self.appNames = appNames
    }
}

/// Maps common Chinese/English application aliases to canonical macOS bundle identifiers and app names.
public enum AppAliasResolver: Sendable {
    private struct AliasEntry: Sendable {
        let displayName: String
        let aliases: [String]
        let bundleIdentifiers: [String]
        let appNames: [String]
    }

    private static let catalog: [AliasEntry] = [
        AliasEntry(displayName: "提醒事项", aliases: ["提醒事项", "提醒", "待办", "reminders"],
                   bundleIdentifiers: ["com.apple.reminders"], appNames: ["Reminders"]),
        AliasEntry(
            displayName: "微信",
            aliases: ["微信", "微信电脑版", "wechat", "weixin", "wx"],
            bundleIdentifiers: ["com.tencent.xinWeChat"],
            appNames: ["WeChat", "微信"]
        ),
        AliasEntry(
            displayName: "浏览器",
            aliases: ["浏览器", "网页浏览器", "browser"],
            bundleIdentifiers: ["com.google.Chrome", "com.apple.Safari", "company.thebrowser.Browser"],
            appNames: ["Google Chrome", "Safari", "Arc"]
        ),
        AliasEntry(
            displayName: "Google Chrome",
            aliases: ["chrome", "克罗姆", "chrome浏览器", "google chrome", "谷歌", "谷歌浏览器"],
            bundleIdentifiers: ["com.google.Chrome"],
            appNames: ["Google Chrome"]
        ),
        AliasEntry(
            displayName: "Safari",
            aliases: ["safari", "safari浏览器", "萨法里", "自带浏览器", "苹果浏览器"],
            bundleIdentifiers: ["com.apple.Safari"],
            appNames: ["Safari"]
        ),
        AliasEntry(
            displayName: "访达",
            aliases: ["访达", "文件管理", "finder", "文件管理器", "文件夹"],
            bundleIdentifiers: ["com.apple.finder"],
            appNames: ["Finder"]
        ),
        AliasEntry(
            displayName: "终端",
            aliases: ["终端", "苹果终端", "终端机", "terminal", "命令行"],
            bundleIdentifiers: ["com.apple.Terminal"],
            appNames: ["Terminal"]
        ),
        AliasEntry(
            displayName: "备忘录",
            aliases: ["备忘录", "苹果备忘录", "notes", "便签"],
            bundleIdentifiers: ["com.apple.Notes"],
            appNames: ["Notes"]
        ),
        AliasEntry(
            displayName: "系统设置",
            aliases: ["设置", "系统偏好设置", "系统设置", "偏好设置", "settings", "system settings"],
            bundleIdentifiers: ["com.apple.systempreferences"],
            appNames: ["System Settings", "System Preferences"]
        ),
        AliasEntry(
            displayName: "日历",
            aliases: ["日历", "苹果日历", "calendar"],
            bundleIdentifiers: ["com.apple.iCal"],
            appNames: ["Calendar"]
        ),
        AliasEntry(
            displayName: "邮件",
            aliases: ["邮件", "邮箱", "mail"],
            bundleIdentifiers: ["com.apple.mail"],
            appNames: ["Mail"]
        ),
        AliasEntry(
            displayName: "信息",
            aliases: ["信息", "短信", "messages"],
            bundleIdentifiers: ["com.apple.MobileSMS"],
            appNames: ["Messages"]
        ),
        AliasEntry(
            displayName: "音乐",
            aliases: ["音乐", "苹果音乐", "music", "apple music"],
            bundleIdentifiers: ["com.apple.Music"],
            appNames: ["Music"]
        ),
        AliasEntry(
            displayName: "网易云音乐",
            aliases: ["网易云", "云音乐", "neteasemusic", "网易云音乐", "netease music"],
            bundleIdentifiers: ["com.netease.163music"],
            appNames: ["NeteaseMusic", "网易云音乐"]
        ),
        AliasEntry(
            displayName: "QQ",
            aliases: ["qq", "扣扣", "企鹅", "腾讯qq"],
            bundleIdentifiers: ["com.tencent.qq"],
            appNames: ["QQ"]
        ),
        AliasEntry(
            displayName: "钉钉",
            aliases: ["钉钉", "钉钉办公", "dingtalk"],
            bundleIdentifiers: ["com.alibaba.DingTalkMac"],
            appNames: ["DingTalk", "钉钉"]
        ),
        AliasEntry(
            displayName: "飞书",
            aliases: ["飞书", "飞书办公", "lark", "feishu"],
            bundleIdentifiers: ["com.electron.lark", "com.bytedance.lark"],
            appNames: ["Lark", "Feishu", "飞书"]
        ),
        AliasEntry(
            displayName: "VS Code",
            aliases: ["vscode", "代码编辑器", "vs代码", "vs code", "visual studio code"],
            bundleIdentifiers: ["com.microsoft.VSCode"],
            appNames: ["Visual Studio Code"]
        ),
        AliasEntry(
            displayName: "Cursor",
            aliases: ["cursor", "cursor编辑器"],
            bundleIdentifiers: ["com.todesktop.230313mzl4w4u92"],
            appNames: ["Cursor"]
        ),
        AliasEntry(
            displayName: "Xcode",
            aliases: ["xcode", "x code"],
            bundleIdentifiers: ["com.apple.dt.Xcode"],
            appNames: ["Xcode"]
        ),
        AliasEntry(
            displayName: "Slack",
            aliases: ["slack"],
            bundleIdentifiers: ["com.tinyspeck.slackmacgap"],
            appNames: ["Slack"]
        ),
        AliasEntry(
            displayName: "Notion",
            aliases: ["notion"],
            bundleIdentifiers: ["notion.id"],
            appNames: ["Notion"]
        ),
        AliasEntry(
            displayName: "计算器",
            aliases: ["计算器", "计算机", "计算工具", "calculator"],
            bundleIdentifiers: ["com.apple.calculator"],
            appNames: ["Calculator"]
        ),
        AliasEntry(
            displayName: "照片",
            aliases: ["照片", "相册", "photos"],
            bundleIdentifiers: ["com.apple.Photos"],
            appNames: ["Photos"]
        ),
        AliasEntry(
            displayName: "预览",
            aliases: ["预览", "preview"],
            bundleIdentifiers: ["com.apple.Preview"],
            appNames: ["Preview"]
        ),
        AliasEntry(
            displayName: "活动监视器",
            aliases: ["活动监视器", "任务管理器", "activity monitor"],
            bundleIdentifiers: ["com.apple.ActivityMonitor"],
            appNames: ["Activity Monitor"]
        ),
        AliasEntry(
            displayName: "Arc",
            aliases: ["arc", "arc 浏览器", "arc浏览器"],
            bundleIdentifiers: ["company.thebrowser.Browser"],
            appNames: ["Arc"]
        ),
        AliasEntry(
            displayName: "Microsoft Edge",
            aliases: ["edge", "edge浏览器", "微软浏览器", "微软edge", "microsoft edge"],
            bundleIdentifiers: ["com.microsoft.edgemac"],
            appNames: ["Microsoft Edge"]
        ),
        AliasEntry(
            displayName: "Firefox",
            aliases: ["firefox", "火狐", "火狐浏览器"],
            bundleIdentifiers: ["org.mozilla.firefox"],
            appNames: ["Firefox"]
        ),
        AliasEntry(
            displayName: "Brave",
            aliases: ["brave", "brave浏览器"],
            bundleIdentifiers: ["com.brave.Browser"],
            appNames: ["Brave Browser"]
        ),
        AliasEntry(
            displayName: "Telegram",
            aliases: ["telegram", "电报"],
            bundleIdentifiers: ["ru.keepcoder.Telegram"],
            appNames: ["Telegram"]
        ),
        AliasEntry(
            displayName: "Spotify",
            aliases: ["spotify"],
            bundleIdentifiers: ["com.spotify.client"],
            appNames: ["Spotify"]
        ),
    ]

    public static func resolve(_ rawInput: String) -> AppAliasResolution {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.lowercased()

        if looksLikeBundleIdentifier(trimmed) {
            return AppAliasResolution(
                displayName: trimmed,
                bundleIdentifiers: [trimmed],
                appNames: []
            )
        }

        if let entry = catalog.first(where: { $0.aliases.contains(normalized) }) {
            return AppAliasResolution(
                displayName: entry.displayName,
                bundleIdentifiers: entry.bundleIdentifiers,
                appNames: entry.appNames
            )
        }

        return AppAliasResolution(
            displayName: trimmed,
            bundleIdentifiers: [],
            appNames: trimmed.isEmpty ? [] : [trimmed]
        )
    }

    private static func looksLikeBundleIdentifier(_ value: String) -> Bool {
        guard !value.contains(" "), value.contains(".") else { return false }
        let parts = value.split(separator: ".")
        return parts.count >= 3 && parts.allSatisfy { !$0.isEmpty }
    }
}

public struct ScrollMemory: Sendable, Equatable {
    public let deltaX: Int32
    public let deltaY: Int32
    public let timestamp: Date
    public let hudSummary: String

    public init(deltaX: Int32, deltaY: Int32, timestamp: Date, hudSummary: String) {
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.timestamp = timestamp
        self.hudSummary = hudSummary
    }
}

public struct FastPathMatch: Sendable, Equatable {
    public let action: AssistantAction
    public let hudSummary: String
    public let isStopCommand: Bool
    fileprivate(set) var searchURL: URL?

    public init(action: AssistantAction, hudSummary: String, isStopCommand: Bool = false) {
        self.action = action
        self.hudSummary = hudSummary
        self.isStopCommand = isStopCommand
    }
}

/// Conservative 0-Token local command router for high-frequency direct commands.
/// Enforces compound-sentence rejection, browser-only foreground gating, and 15-second repeat-scroll memory.
public enum LocalCommandRouter: Sendable {
    public static let repeatScrollWindowSeconds: TimeInterval = 15.0

    public static let knownBrowserBundleIdentifiers: Set<String> = [
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.google.Chrome.beta",
        "company.thebrowser.Browser",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.Beta",
        "com.microsoft.edgemac.Dev",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly",
        "com.brave.Browser",
        "com.brave.Browser.beta",
        "com.brave.Browser.nightly",
    ]

    private static let globalCompoundChineseMarkers = [
        "然后", "并且", "再帮我", "之后", "顺便", "接着", "而且", "同时", "再去", "再把", "并把", "完再", "完了", "后再",
    ]

    private static let globalCompoundEnglishWords = [
        "and", "then", "after", "also", "plus",
    ]

    private static let stopCommands: Set<String> = [
        "停止", "取消", "别动", "停", "停下", "算了", "stop", "cancel",
    ]

    private static let repeatScrollCommands: Set<String> = [
        "再来一次", "再多一点", "再来一点", "再滚一点", "继续滚", "继续滚动", "再滑一点", "again", "more", "scroll more",
    ]

    private static let scrollUpLittleCommands: Set<String> = [
        "向上滚动一点", "往上滚一点", "向上滑一点", "往上滑一点", "向上一点", "往上一点",
        "scroll up a little", "scroll up a bit",
    ]

    private static let scrollUpPageCommands: Set<String> = [
        "向上滚动一页", "往上滚一页", "向上滑一页", "往上滑一页", "向上翻一页", "往上翻一页", "向上一页",
        "scroll up a page", "scroll up one page",
    ]

    private static let scrollUpCommands: Set<String> = [
        "向上滚动", "往上滚动", "往上滚", "向上滚", "向上滑", "往上滑", "上滑", "上滚", "scroll up",
    ]

    private static let scrollDownLittleCommands: Set<String> = [
        "向下滚动一点", "往下滚一点", "向下滑一点", "往下滑一点", "向下一点", "往下一点",
        "scroll down a little", "scroll down a bit",
    ]

    private static let scrollDownPageCommands: Set<String> = [
        "向下滚动一页", "往下滚一页", "向下滑一页", "往下滑一页", "向下翻一页", "往下翻一页", "向下一页",
        "scroll down a page", "scroll down one page",
    ]

    private static let scrollDownCommands: Set<String> = [
        "向下滚动", "往下滚动", "往下滚", "向下滚", "向下滑", "往下滑", "下滑", "下滚", "scroll down",
    ]

    private static let previousPageCommands: Set<String> = [
        "上一页", "往上翻页", "向上翻页", "翻到上一页", "page up", "previous page",
    ]

    private static let nextPageCommands: Set<String> = [
        "下一页", "往下翻页", "向下翻页", "翻到下一页", "page down", "next page",
    ]

    private static let zoomInCommands: Set<String> = [
        "放大", "放大一点", "放大页面", "zoom in",
    ]

    private static let zoomOutCommands: Set<String> = [
        "缩小", "缩小一点", "缩小页面", "zoom out",
    ]

    private static let undoCommands: Set<String> = [
        "撤销", "撤回", "撤销一下", "undo",
    ]

    private static let findCommands: Set<String> = [
        "查找", "页面查找", "页内查找", "find",
    ]

    private static let pointerLeftClickCommands: Set<String> = [
        "点击这里", "点这里", "点一下这里", "点一下", "单击", "单击这里", "鼠标点击", "左键点击", "click here", "click",
    ]

    private static let pointerDoubleClickCommands: Set<String> = [
        "双击", "双击这里", "点两下", "点两下这里", "double click", "double click here",
    ]

    private static let pointerRightClickCommands: Set<String> = [
        "右键", "右键这里", "右键点击", "右击", "右击这里", "点右键", "right click", "right click here",
    ]

    private static let browserRefreshCommands: Set<String> = [
        "刷新", "刷新一下", "刷新页面", "重新加载", "reload", "refresh",
    ]

    private static let browserBackCommands: Set<String> = [
        "后退", "返回上一页", "网页后退", "回退", "go back", "back",
    ]

    private static let browserForwardCommands: Set<String> = [
        "前进", "网页前进", "向前", "go forward", "forward",
    ]

    private static let browserNewTabCommands: Set<String> = [
        "新建标签页", "新标签页", "打开新标签页", "开个新标签页", "new tab",
    ]

    private static let browserPreviousTabCommands: Set<String> = [
        "上一个标签页", "前一个标签页", "上一个标签", "切到上一个标签页", "切换到上一个标签页", "previous tab", "prev tab",
    ]

    private static let browserNextTabCommands: Set<String> = [
        "下一个标签页", "后一个标签页", "下一个标签", "切到下一个标签页", "切换到下一个标签页", "next tab",
    ]

    public static let knownTerminalBundleIdentifiers: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "com.github.wez.wezterm",
    ]

    private static let terminalClearCommands: Set<String> = [
        "清屏", "清空屏幕", "清空终端", "清除屏幕", "清空命令行", "clear", "clear screen", "clear terminal",
    ]

    private static let terminalInterruptCommands: Set<String> = [
        "中断命令", "终止命令", "停止运行", "终止运行", "中断运行", "interrupt", "control c", "ctrl c",
    ]

    private static let terminalNewWindowCommands: Set<String> = [
        "新建终端窗口", "开个新终端窗口", "new terminal window",
    ]

    private static let terminalNewTabCommands: Set<String> = [
        "新建终端标签", "新建终端标签页", "开个新终端标签", "new terminal tab",
    ]

    public static func isKnownBrowser(_ bundleIdentifier: String?) -> Bool {
        guard let id = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            return false
        }
        return knownBrowserBundleIdentifiers.contains(id)
    }

    public static func isKnownTerminal(_ bundleIdentifier: String?) -> Bool {
        guard let id = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            return false
        }
        return knownTerminalBundleIdentifiers.contains(id)
    }

    public static func match(
        _ rawTranscript: String,
        activeBundleIdentifier: String? = nil,
        lastScroll: ScrollMemory? = nil,
        now: Date = Date(),
        searchEngine: String = "google",
        isApplication: (String) -> Bool = { _ in false }
    ) -> FastPathMatch? {
        var cleaned = LocalFastPath.normalizeOuter(rawTranscript)
        guard !cleaned.isEmpty else { return nil }

        cleaned = LocalFastPath.stripPolitePrefixes(cleaned)
        cleaned = LocalFastPath.normalizeOuter(cleaned)
        guard !cleaned.isEmpty else { return nil }

        // Hard Rule 1: Reject compound / multi-intent sentences unconditionally (unless direct URL open).
        if containsGlobalCompoundClause(cleaned) {
            return nil
        }

        let lower = cleaned.lowercased()

        if let search = LocalFastPath.browserSearch(rawTranscript, engine: searchEngine) { return search }

        // 1. Whole-sentence stop / cancel / don't move
        if stopCommands.contains(lower) {
            return FastPathMatch(
                action: .wait(milliseconds: 0),
                hudSummary: "⏹ 已停止",
                isStopCommand: true
            )
        }

        // 2. Repeat last scroll within 15s window (only when prior scroll exists)
        if repeatScrollCommands.contains(lower) {
            guard let lastScroll else { return nil }
            let elapsed = now.timeIntervalSince(lastScroll.timestamp)
            guard elapsed >= 0 && elapsed <= repeatScrollWindowSeconds else { return nil }
            let hud = lastScroll.deltaY > 0 ? "✓ 继续向上滚动" : "✓ 继续向下滚动"
            return FastPathMatch(
                action: .scroll(at: nil, deltaX: lastScroll.deltaX, deltaY: lastScroll.deltaY),
                hudSummary: hud
            )
        }

        // 3. Scroll up/down (little / page / standard)
        if scrollUpLittleCommands.contains(lower) {
            return FastPathMatch(action: .scroll(at: nil, deltaX: 0, deltaY: 160), hudSummary: "✓ 已向上滚动一点")
        }
        if scrollUpPageCommands.contains(lower) {
            return FastPathMatch(action: .scroll(at: nil, deltaX: 0, deltaY: 720), hudSummary: "✓ 已向上滚动一页")
        }
        if scrollUpCommands.contains(lower) {
            return FastPathMatch(action: .scroll(at: nil, deltaX: 0, deltaY: 360), hudSummary: "✓ 已向上滚动")
        }
        if scrollDownLittleCommands.contains(lower) {
            return FastPathMatch(action: .scroll(at: nil, deltaX: 0, deltaY: -160), hudSummary: "✓ 已向下滚动一点")
        }
        if scrollDownPageCommands.contains(lower) {
            return FastPathMatch(action: .scroll(at: nil, deltaX: 0, deltaY: -720), hudSummary: "✓ 已向下滚动一页")
        }
        if scrollDownCommands.contains(lower) {
            return FastPathMatch(action: .scroll(at: nil, deltaX: 0, deltaY: -360), hudSummary: "✓ 已向下滚动")
        }

        // 4. Previous / Next page
        if previousPageCommands.contains(lower) {
            return FastPathMatch(action: .hotkey(key: "pageup", modifiers: []), hudSummary: "✓ 上一页")
        }
        if nextPageCommands.contains(lower) {
            return FastPathMatch(action: .hotkey(key: "pagedown", modifiers: []), hudSummary: "✓ 下一页")
        }

        // 5. Zoom in / Zoom out
        if zoomInCommands.contains(lower) {
            return FastPathMatch(action: .hotkey(key: "=", modifiers: [.command]), hudSummary: "✓ 已放大")
        }
        if zoomOutCommands.contains(lower) {
            return FastPathMatch(action: .hotkey(key: "-", modifiers: [.command]), hudSummary: "✓ 已缩小")
        }

        // 6. Undo / Find
        if undoCommands.contains(lower) {
            return FastPathMatch(action: .shortcut(.undo), hudSummary: "✓ 已撤销")
        }
        if findCommands.contains(lower) {
            return FastPathMatch(action: .shortcut(.find), hudSummary: "✓ 已打开查找")
        }

        // 7. Pointer click / double-click / right-click
        if pointerDoubleClickCommands.contains(lower) {
            return FastPathMatch(
                action: .clickAtPointer(button: .left, clickCount: 2),
                hudSummary: "✓ 已双击"
            )
        }
        if pointerRightClickCommands.contains(lower) {
            return FastPathMatch(
                action: .clickAtPointer(button: .right, clickCount: 1),
                hudSummary: "✓ 已右键点击"
            )
        }
        if pointerLeftClickCommands.contains(lower) {
            return FastPathMatch(
                action: .clickAtPointer(button: .left, clickCount: 1),
                hudSummary: "✓ 已点击"
            )
        }

        // 8. Hard Rule 2: Browser-gated commands (refresh / back / forward / new tab / prev & next tab)
        if browserRefreshCommands.contains(lower) {
            guard isKnownBrowser(activeBundleIdentifier) else { return nil }
            return FastPathMatch(action: .hotkey(key: "r", modifiers: [.command]), hudSummary: "✓ 已刷新页面")
        }
        if browserBackCommands.contains(lower) {
            guard isKnownBrowser(activeBundleIdentifier) else { return nil }
            return FastPathMatch(action: .hotkey(key: "[", modifiers: [.command]), hudSummary: "✓ 已后退")
        }
        if browserForwardCommands.contains(lower) {
            guard isKnownBrowser(activeBundleIdentifier) else { return nil }
            return FastPathMatch(action: .hotkey(key: "]", modifiers: [.command]), hudSummary: "✓ 已前进")
        }
        if browserNewTabCommands.contains(lower) {
            guard isKnownBrowser(activeBundleIdentifier) else { return nil }
            return FastPathMatch(action: .shortcut(.newTab), hudSummary: "✓ 已新建标签页")
        }
        if browserPreviousTabCommands.contains(lower) {
            guard isKnownBrowser(activeBundleIdentifier) else { return nil }
            return FastPathMatch(action: .hotkey(key: "[", modifiers: [.command, .shift]), hudSummary: "✓ 上一个标签页")
        }
        if browserNextTabCommands.contains(lower) {
            guard isKnownBrowser(activeBundleIdentifier) else { return nil }
            return FastPathMatch(action: .hotkey(key: "]", modifiers: [.command, .shift]), hudSummary: "✓ 下一个标签页")
        }

        // 8.5 Terminal-gated high-frequency commands (strictly scoped to known terminal emulators)
        if terminalClearCommands.contains(lower) {
            guard isKnownTerminal(activeBundleIdentifier) else { return nil }
            return FastPathMatch(action: .hotkey(key: "k", modifiers: [.command]), hudSummary: "✓ 已清屏")
        }
        if terminalInterruptCommands.contains(lower) {
            guard isKnownTerminal(activeBundleIdentifier) else { return nil }
            return FastPathMatch(action: .hotkey(key: "c", modifiers: [.control]), hudSummary: "✓ 已中断命令")
        }
        if terminalNewWindowCommands.contains(lower) {
            guard isKnownTerminal(activeBundleIdentifier) else { return nil }
            return FastPathMatch(action: .hotkey(key: "n", modifiers: [.command]), hudSummary: "✓ 已新建终端窗口")
        }
        if terminalNewTabCommands.contains(lower) {
            guard isKnownTerminal(activeBundleIdentifier) else { return nil }
            return FastPathMatch(action: .hotkey(key: "t", modifiers: [.command]), hudSummary: "✓ 已新建终端标签")
        }

        if let quit = LocalFastPath.matchQuitCommand(cleaned, isApplication: isApplication) { return quit }
        return LocalFastPath.matchOpenCommand(cleaned)
    }

    private static func containsGlobalCompoundClause(_ text: String) -> Bool {
        let lower = text.lowercased()
        // Allow direct URLs to pass through untouched.
        if lower.contains("http://") || lower.contains("https://") {
            return false
        }
        for marker in globalCompoundChineseMarkers where text.contains(marker) {
            return true
        }
        let tokens = lower.split { ch in
            !(ch.isLetter || ch.isNumber)
        }.map(String.init)
        for word in globalCompoundEnglishWords where tokens.contains(word) {
            return true
        }
        return false
    }
}

/// 0-Token local intent matcher for high-frequency direct commands (`openApp` / `openURL`).
/// Executes immediately without screen capture, OCR, AX traversal, or LLM calls.
public enum LocalFastPath: Sendable {
    private static let siteAliases: [String: (url: String, label: String)] = [
        "百度": ("https://www.baidu.com", "百度"),
        "baidu": ("https://www.baidu.com", "百度"),
        "谷歌": ("https://www.google.com", "Google"),
        "google": ("https://www.google.com", "Google"),
        "b站": ("https://www.bilibili.com", "B站"),
        "哔哩哔哩": ("https://www.bilibili.com", "B站"),
        "bilibili": ("https://www.bilibili.com", "B站"),
        "github": ("https://github.com", "GitHub"),
        "知乎": ("https://www.zhihu.com", "知乎"),
        "youtube": ("https://www.youtube.com", "YouTube"),
        "油管": ("https://www.youtube.com", "YouTube"),
    ]

    private static let chineseOpenPrefixes = [
        "打开一下", "启动一下", "切换到", "切到", "回到", "打开", "启动", "开启", "开一下", "运行",
    ]

    private static let englishOpenPrefixes = [
        "switch to ", "open ", "launch ", "start ",
    ]

    private static let japaneseOpenSuffixes = [
        "を開いてください", "を開いて", "を起動してください", "を起動して", "を起動", "を開く",
    ]

    private static let chinesePolitePrefixes = [
        "帮我", "麻烦", "请", "给我", "帮忙",
    ]

    private static let englishPolitePrefixes = [
        "please ", "can you ", "could you ",
    ]

    private static let compoundChineseMarkers = [
        "并且", "然后", "接着", "并", "再", "给", "发", "搜", "查", "点", "输入", "写", "找", "问",
    ]

    private static let compoundEnglishMarkers = [
        " and ", " then ", " search ", " find ", " click ", " send ", " type ", " to ",
    ]

    private static let colloquialTargetPrefixes = [
        "我电脑当中的", "我电脑里面的", "我电脑里的", "我电脑上的",
        "电脑当中的", "电脑里面的", "电脑里的", "电脑上的",
        "本机里的", "本机上的", "本机的",
        "那个", "这个", "一下", "帮我", "请", "麻烦", "给我", "帮忙",
    ]

    private static let webIntentMarkers = [
        "官方网站", "官网", "网站", "网页", "主页", "首页", "页面",
        "official site", "website", "homepage", "webpage",
    ]

    private static let explicitWebURLPrefixes = [
        "网页", "网站",
    ]

    public static func match(
        _ rawTranscript: String,
        activeBundleIdentifier: String? = nil,
        lastScroll: ScrollMemory? = nil,
        now: Date = Date(),
        searchEngine: String = "google"
    ) -> FastPathMatch? {
        LocalCommandRouter.match(
            rawTranscript,
            activeBundleIdentifier: activeBundleIdentifier,
            lastScroll: lastScroll,
            now: now, searchEngine: searchEngine
        )
    }

    static func scopedSearch(_ text: String) -> Bool {
        let compact = text.filter { !$0.isWhitespace }
        return compact.range(of: #"当前页|页面|页内|本页|网页内|本地|在微信|在.{1,24}(里|内|中|搜|查)|.{1,16}(里|内)(搜|查)|^(微信|设置|文件|通讯录|聊天记录)(搜|查)|(?:设置|文件|微信|应用|软件|文档|聊天记录)(?:里|内|中)|(?:搜|查)(?:索|一下)?(?:微信|设置|文件)(?:联系人|聊天记录|中的)"#,
                             options: .regularExpression) != nil
    }

    static func browserSearch(_ raw: String, engine: String) -> FastPathMatch? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = stripPolitePrefixes(text)
        guard let prefix = ["搜索一下", "搜一下", "搜索", "搜", "查一下", "查"].first(where: cleaned.hasPrefix),
              prefix != "查" || text.hasPrefix("帮我查") && !text.hasPrefix("帮我查找"),
              !scopedSearch(cleaned) else { return nil }
        let query = cleaned.dropFirst(prefix.count).trimmingCharacters(in: CharacterSet(charactersIn: " ：:。\t\n"))
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        guard !query.isEmpty, let encoded = query.addingPercentEncoding(withAllowedCharacters: safe) else { return nil }
        let template: String
        switch engine.lowercased() {
        case "google": template = "https://www.google.com/search?q={query}"
        case "bing": template = "https://www.bing.com/search?q={query}"
        case "baidu": template = "https://www.baidu.com/s?wd={query}"
        default:
            guard engine.hasPrefix("https://"),
                  let slash = engine.dropFirst(8).firstIndex(of: "/"),
                  !engine[..<slash].contains("{query}"), engine[slash...].contains("{query}"),
                  !engine.contains("#"), !engine.contains("\\") else { return nil }
            template = engine
        }
        let target = template.replacingOccurrences(of: "{query}", with: encoded)
        guard let url = sanitizeWebURL(target), url.user == nil, url.password == nil, url.port == nil else { return nil }
        var match = FastPathMatch(action: .openURL(url: url.absoluteString), hudSummary: "✓ 已打开搜索")
        match.searchURL = url
        return match
    }

    static func matchQuitCommand(_ text: String, isApplication: (String) -> Bool) -> FastPathMatch? {
        guard let prefix = ["关闭", "关掉", "退出", "quit ", "exit ", "close "].first(where: text.lowercased().hasPrefix) else { return nil }
        let target = stripTrailingFillers(String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces))
        guard !target.isEmpty, !containsCompoundIntent(target),
              target.range(of: #"窗口|标签|页面|网页|选项卡|\b(?:tabs?|windows?|pages?)\b"#,
                           options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        let app = AppAliasResolver.resolve(target)
        guard !app.bundleIdentifiers.isEmpty || isApplication(target) else { return nil }
        return FastPathMatch(action: .quitApp(target), hudSummary: "正在退出 " + app.displayName)
    }

    static func matchOpenCommand(_ cleaned: String) -> FastPathMatch? {
        guard let target = extractOpenTarget(from: cleaned) else {
            return nil
        }

        let trimmedTarget = stripTrailingFillers(target)
        guard !trimmedTarget.hasPrefix("计算器算"), !trimmedTarget.hasPrefix("计算器 算"),
              !trimmedTarget.isEmpty, !containsCompoundIntent(trimmedTarget) else {
            return nil
        }

        if let normalizedURL = normalizeWebTarget(trimmedTarget) {
            return FastPathMatch(
                action: .openURL(url: normalizedURL.url),
                hudSummary: "✓ 已打开 \(normalizedURL.label)"
            )
        }

        if containsWebIntentMarker(trimmedTarget) {
            if let explicitURL = extractExplicitURLFromWebTarget(trimmedTarget) {
                return FastPathMatch(
                    action: .openURL(url: explicitURL.url),
                    hudSummary: "✓ 已打开 \(explicitURL.label)"
                )
            }
            return nil
        }

        let displayName = AppAliasResolver.resolve(trimmedTarget).displayName
        return FastPathMatch(
            action: .openApp(nameOrBundleId: trimmedTarget),
            hudSummary: "✓ 已打开 \(displayName)"
        )
    }

    /// Normalizes a raw URL or domain string into an `https://` URL, rejecting unsafe schemes.
    public static func sanitizeWebURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return nil }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            guard let url = URL(string: trimmed),
                  let host = url.host,
                  !host.isEmpty
            else {
                return nil
            }
            return url
        }

        if trimmed.contains("://") || lower.hasPrefix("javascript:") || lower.hasPrefix("file:") || lower.hasPrefix("data:") {
            return nil
        }

        guard looksLikeDomain(trimmed) else { return nil }
        return URL(string: "https://\(trimmed)")
    }

    static func normalizeOuter(_ raw: String) -> String {
        let trimSet = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "。，！？、.,!?;；:：\"'“”‘’"))
        return raw.trimmingCharacters(in: trimSet)
    }

    static func stripPolitePrefixes(_ text: String) -> String {
        var current = text
        var changed = true
        while changed {
            changed = false
            for prefix in chinesePolitePrefixes {
                if current.hasPrefix(prefix) {
                    current = String(current.dropFirst(prefix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                }
            }
            let lower = current.lowercased()
            for prefix in englishPolitePrefixes {
                if lower.hasPrefix(prefix) {
                    current = String(current.dropFirst(prefix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                    break
                }
            }
        }
        return current
    }

    private static func extractOpenTarget(from text: String) -> String? {
        for prefix in chineseOpenPrefixes {
            if text.hasPrefix(prefix) {
                return String(text.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        let lower = text.lowercased()
        for prefix in englishOpenPrefixes {
            if lower.hasPrefix(prefix) {
                return String(text.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        for suffix in japaneseOpenSuffixes {
            if text.hasSuffix(suffix) {
                return String(text.dropLast(suffix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        return nil
    }

    private static func stripTrailingFillers(_ text: String) -> String {
        var current = normalizeOuter(text)
        var changed = true
        while changed {
            changed = false
            for prefix in colloquialTargetPrefixes {
                if current.hasPrefix(prefix) && current.count > prefix.count {
                    current = String(current.dropFirst(prefix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                    break
                }
            }
        }
        var suffixChanged = true
        while suffixChanged {
            suffixChanged = false
            for suffix in ["应用", "软件", "app", "App", "APP", "吧", "呀", "啊", "一下"] {
                if current.hasSuffix(suffix) && current.count > suffix.count {
                    current = String(current.dropLast(suffix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    suffixChanged = true
                    break
                }
            }
        }
        return normalizeOuter(current)
    }

    private static func containsWebIntentMarker(_ target: String) -> Bool {
        let lower = target.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return false
        }
        return webIntentMarkers.contains(where: { lower.contains($0) })
    }

    private static func extractExplicitURLFromWebTarget(_ target: String) -> (url: String, label: String)? {
        for prefix in explicitWebURLPrefixes where target.hasPrefix(prefix) && target.count > prefix.count {
            let remainder = normalizeOuter(String(target.dropFirst(prefix.count)))
            if let sanitized = sanitizeWebURL(remainder) {
                return (sanitized.absoluteString, sanitized.host ?? remainder)
            }
        }
        return nil
    }

    private static func containsCompoundIntent(_ target: String) -> Bool {
        let lower = target.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return false
        }
        for marker in compoundChineseMarkers where target.contains(marker) {
            return true
        }
        for marker in compoundEnglishMarkers where lower.contains(marker) {
            return true
        }
        return false
    }

    private static func normalizeWebTarget(_ target: String) -> (url: String, label: String)? {
        let lower = target.lowercased()
        if let alias = siteAliases[lower] {
            return alias
        }
        if let sanitized = sanitizeWebURL(target) {
            return (sanitized.absoluteString, sanitized.host ?? target)
        }
        return nil
    }

    private static func looksLikeDomain(_ value: String) -> Bool {
        guard !value.contains(" "), value.contains(".") else { return false }
        let hostPart = value.split(separator: "/").first.map(String.init) ?? value
        let labels = hostPart.split(separator: ".")
        guard labels.count >= 2, let tld = labels.last else { return false }
        let validTLDs: Set<String> = [
            "com", "cn", "org", "net", "io", "ai", "dev", "app", "co", "edu", "gov", "jp", "uk", "me", "tv", "gg", "so",
        ]
        return validTLDs.contains(tld.lowercased())
    }
}
