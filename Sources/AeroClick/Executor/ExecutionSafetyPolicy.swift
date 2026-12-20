import AppKit

enum ExecutionSafetyPolicy {
    private static let trustedApps: Set<String> = [
        "com.tencent.xinwechat", "com.google.chrome", "com.apple.safari", "company.thebrowser.browser",
        "com.apple.finder", "com.apple.notes", "com.apple.systempreferences", "com.apple.ical",
        "com.apple.reminders", "com.apple.music", "com.apple.calculator", "com.apple.preview", "com.apple.photos"
    ]
    private static let sites: Set<String> = [
        "github.com", "www.google.com", "www.baidu.com", "www.bilibili.com", "www.zhihu.com", "www.youtube.com"
    ]
    private static let extraTerminalBundleIdentifiers: Set<String> = [
        "co.zeit.hyper",
        "dev.warp.warp",
        "dev.warp.warp-preview",
    ]
    private static let standaloneTerminalNames: Set<String> = [
        "terminal", "终端", "iterm", "iterm2", "warp", "ghostty", "alacritty", "kitty", "wezterm", "hyper"
    ]
    private static let ideBundleIdentifiers: Set<String> = [
        "com.microsoft.vscode",
        "com.microsoft.vscodeinsiders",
        "com.vscodium",
        "com.todesktop.230313mzl4w4u92",
        "com.exafunction.windsurf",
        "com.apple.dt.xcode",
        "com.google.android.studio",
    ]
    private static let ideBundlePrefixes: [String] = [
        "com.jetbrains.",
        "com.cursor.",
        "com.exafunction.windsurf",
        "com.microsoft.vscode",
    ]
    private static let ideNames: Set<String> = [
        "visual studio code", "vscode", "code", "cursor", "windsurf", "xcode",
        "intellij idea", "pycharm", "webstorm", "goland", "clion", "rider",
        "phpstorm", "rubymine", "datagrip", "fleet", "android studio",
    ]
    private static let terminalTitleKeywords: [String] = [
        "terminal", "终端", "zsh", "bash", "fish", "shell", "console", "控制台",
        "debug console", "lldb", "pwsh", "tmux", "ssh",
    ]
    private static let sensitiveMarkers: [String] = [
        "sk-", "ghp_", "aiza", "bearer ", "password", "passwd", "secret", "token", "apikey", "api_key"
    ]
    private static let tierAChineseKeywords: [String] = [
        "发送", "允许", "删除", "彻底删除", "清空", "销毁", "卸载",
        "付款", "支付", "转账", "确认付款", "立即支付", "下单", "结算",
        "提交", "同意", "批准", "授权", "发布", "发表",
        "确认提交", "确认发送", "确认支付", "立即下单", "格式化",
    ]
    private static let tierAEnglishPhrases: [[String]] = [
        ["send"], ["allow"], ["delete"], ["remove"], ["erase"], ["uninstall"],
        ["pay"], ["payment"], ["purchase"], ["transfer"], ["checkout"],
        ["submit"], ["approve"], ["authorize"], ["agree"], ["consent"],
        ["publish"], ["place", "order"], ["wipe"], ["format"],
    ]
    private static let tierBChineseKeywords: [String] = [
        "确定", "确认", "继续",
    ]
    private static let tierBEnglishPhrases: [[String]] = [
        ["ok"], ["confirm"], ["continue"], ["accept"], ["yes"],
    ]
    private static let highRiskContextChineseKeywords: [String] = [
        "删除", "移除", "覆盖", "重置", "支付", "购买", "永久", "权限",
    ]
    private static let highRiskContextEnglishPhrases: [[String]] = [
        ["delete"], ["remove"], ["overwrite"], ["reset"], ["permanently"], ["payment"], ["revoke"],
    ]
    private static let safeNegationChinesePrefixes: [String] = [
        "暂不", "取消", "拒绝", "不",
    ]
    private static let safeNegationEnglishPrefixes: [String] = [
        "don't", "do not", "cancel", "disagree", "decline",
    ]
    private static let destructiveChineseKeywords: [String] = [
        "删除", "清空", "卸载", "格式化", "覆盖", "永久",
    ]
    private static let destructiveEnglishPhrases: [[String]] = [
        ["delete"], ["erase"], ["wipe"], ["format"], ["uninstall"], ["overwrite"], ["remove"],
    ]

    @MainActor static func expectedBundles(after action: AssistantAction?) -> Set<String> {
        switch action {
        case let .openApp(name):
            return Set(AppAliasResolver.resolve(name).bundleIdentifiers.map { $0.lowercased() })
        case let .openURL(raw):
            guard let url = LocalFastPath.sanitizeWebURL(raw),
                  let handler = NSWorkspace.shared.urlForApplication(toOpen: url),
                  let id = Bundle(url: handler)?.bundleIdentifier else { return [] }
            return [id.lowercased()]
        default: return []
        }
    }

    static func isClickOrInputAction(_ action: AssistantAction) -> Bool {
        switch action {
        case .clickElement, .click, .doubleClick, .clickAtPointer, .typeText, .hotkey, .shortcut:
            return true
        default:
            return false
        }
    }

    static func isPasteAction(_ action: AssistantAction) -> Bool {
        switch action {
        case .shortcut(.paste, _, _, _):
            return true
        case let .hotkey(key, modifiers, _):
            let normalizedKey = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard normalizedKey == "v" else { return false }
            let modSet = Set(modifiers)
            return modSet.contains(.command) && !modSet.contains(.control)
        default:
            return false
        }
    }

    static func isStandaloneTerminal(bundle: String?, appName: String? = nil) -> Bool {
        if let bundle = normalizedToken(bundle) {
            if LocalCommandRouter.knownTerminalBundleIdentifiers.contains(where: {
                $0.caseInsensitiveCompare(bundle) == .orderedSame
            }) || extraTerminalBundleIdentifiers.contains(bundle) || bundle.hasPrefix("dev.warp.warp") {
                return true
            }
        }
        if let name = normalizedToken(appName), standaloneTerminalNames.contains(name) {
            return true
        }
        return false
    }

    static func isIDE(bundle: String?, appName: String? = nil) -> Bool {
        if let bundle = normalizedToken(bundle) {
            if ideBundleIdentifiers.contains(bundle)
                || ideBundlePrefixes.contains(where: { bundle.hasPrefix($0) })
                || bundle.contains("cursor")
                || bundle.contains("windsurf")
            {
                return true
            }
        }
        if let name = normalizedToken(appName) {
            if ideNames.contains(name) || name.contains("jetbrains") || name.contains("visual studio code") {
                return true
            }
        }
        return false
    }

    static func hasTerminalTitleOrFocus(windowTitle: String?) -> Bool {
        guard let lower = normalizedToken(windowTitle) else { return false }
        if terminalTitleKeywords.contains(where: { lower.contains($0) }) {
            return true
        }
        let tokens = lower.split { !($0.isLetter || $0.isNumber) }
        return tokens.contains("sh")
    }

    static func actionSummary(
        for action: AssistantAction,
        elementMap: SoMElementMap = .empty,
        clipboardText: String? = nil
    ) -> String {
        switch action {
        case let .openApp(name):
            return "打开应用 \(redactedPreview(name, maxChars: 24))"
        case let .openURL(raw):
            let host = LocalFastPath.sanitizeWebURL(raw)?.host ?? redactedPreview(raw, maxChars: 24)
            return "打开网页 \(redactedPreview(host, maxChars: 28))"
        case let .typeText(text, _):
            let lineCount = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
            let preview = redactedPreview(text, maxChars: 10)
            if lineCount > 1 {
                return "输入文字(\(lineCount)行/\(text.count)字: \(preview))"
            }
            return "输入文字(\(text.count)字: \(preview))"
        case let .shortcut(.paste, _, submit, _):
            return pasteSummary(hotkeyLabel: "⌘+V", submit: submit, clipboardText: clipboardText)
        case let .shortcut(shortcut, query, submit, _):
            let binding = shortcut.keyBinding
            let keyLabel = formatHotkey(key: binding.key, modifiers: binding.modifiers)
            if let query {
                let preview = redactedPreview(query, maxChars: 10)
                return "快捷键 \(keyLabel)+输入(\(query.count)字: \(preview))\(submit ? "+回车" : "")"
            }
            return "快捷键 \(keyLabel)\(submit ? "+回车" : "")"
        case let .hotkey(key, modifiers, _):
            let keyLabel = formatHotkey(key: key, modifiers: modifiers)
            if isPasteAction(action) {
                return pasteSummary(hotkeyLabel: keyLabel, submit: false, clipboardText: clipboardText)
            }
            return "按键 \(keyLabel)"
        case let .clickElement(id, _, _):
            if let label = elementMap.element(for: id)?.label, !label.isEmpty {
                return "点击元素 [\(id)] \"\(redactedPreview(label, maxChars: 16))\""
            }
            return "点击元素 [\(id)]"
        case let .click(_, button, _):
            return "点击坐标(\(button == .right ? "右键" : "左键"))"
        case .doubleClick:
            return "双击坐标"
        case .clickAtPointer:
            return "在指针处点击"
        case let .appAdapter(.runShortcut(name, _)):
            return "运行快捷指令 \(redactedPreview(name, maxChars: 20))"
        case .appAdapter:
            return "执行应用适配操作"
        case .scroll, .scrollStep, .scrollUntilText:
            return "滚动查找"
        case .wait:
            return "等待界面"
        default:
            return "执行操作"
        }
    }

    static func normalizeButtonLabel(_ raw: String) -> String {
        var text = raw
            .replacingOccurrences(of: "’", with: "'")
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        while !text.isEmpty {
            if text.hasSuffix("...") {
                text.removeLast(3)
            } else if text.hasSuffix("->") {
                text.removeLast(2)
            } else if text.hasSuffix("…") || text.hasSuffix("→") || text.hasSuffix(">") {
                text.removeLast(1)
            } else {
                break
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    static func isHighRiskButtonLabel(_ label: String) -> Bool {
        let normalized = normalizeButtonLabel(label)
        guard !normalized.isEmpty else { return false }
        let tokens = englishWordTokens(in: normalized)
        if hasSafeNegationPrefix(normalized) {
            return containsDestructiveKeyword(normalized: normalized, tokens: tokens)
        }
        return tierAChineseKeywords.contains(where: { normalized.contains($0) })
            || containsEnglishPhrase(tierAEnglishPhrases, in: tokens)
    }

    static func isTierBButtonLabel(_ label: String) -> Bool {
        let normalized = normalizeButtonLabel(label)
        guard !normalized.isEmpty else { return false }
        let tokens = englishWordTokens(in: normalized)
        if hasSafeNegationPrefix(normalized) {
            return containsDestructiveKeyword(normalized: normalized, tokens: tokens)
        }
        return tierBChineseKeywords.contains(where: { normalized.contains($0) })
            || containsEnglishPhrase(tierBEnglishPhrases, in: tokens)
    }

    static func hasHighRiskWindowContext(_ windowTitle: String?) -> Bool {
        guard let windowTitle else { return false }
        let normalized = normalizeButtonLabel(windowTitle)
        guard !normalized.isEmpty else { return false }
        let tokens = englishWordTokens(in: normalized)
        return highRiskContextChineseKeywords.contains(where: { normalized.contains($0) })
            || containsEnglishPhrase(highRiskContextEnglishPhrases, in: tokens)
    }

    static func contextualButtonRisk(
        _ action: AssistantAction,
        elementMap: SoMElementMap = .empty,
        windowTitle: String? = nil
    ) -> String? {
        guard case let .clickElement(id, _, _) = action,
              let label = elementMap.element(for: id)?.label,
              hasHighRiskWindowContext(windowTitle),
              isTierBButtonLabel(label)
        else {
            return nil
        }
        let summary = actionSummary(for: action, elementMap: elementMap)
        return "高危操作 · \(summary)"
    }

    static func risk(_ action: AssistantAction) -> String? {
        switch action {
        case let .openApp(name):
            let ids = AppAliasResolver.resolve(name).bundleIdentifiers
            return !ids.isEmpty && ids.allSatisfy { trustedApps.contains($0.lowercased()) }
                ? nil
                : "打开未信任应用 · \(actionSummary(for: action))"
        case let .openURL(raw):
            guard let url = LocalFastPath.sanitizeWebURL(raw) else { return nil } // Executor rejects invalid URLs.
            guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil,
                  sites.contains(url.host?.lowercased() ?? "")
            else {
                return "访问外站 · \(actionSummary(for: action))"
            }
        case let .typeText(text, _), let .shortcut(_, text?, _, _):
            if text.contains(where: \.isNewline) {
                return "输入含换行 · \(actionSummary(for: action))"
            }
        default: break
        }
        return nil
    }

    static func terminalRisk(_ action: AssistantAction, bundle: String?) -> String? {
        terminalOrPasteRisk(action, bundle: bundle)
    }

    static func terminalOrPasteRisk(
        _ action: AssistantAction,
        bundle: String?,
        appName: String? = nil,
        windowTitle: String? = nil,
        clipboardText: String? = nil,
        crossApp: Bool = false,
        elementMap: SoMElementMap = .empty
    ) -> String? {
        let summary = actionSummary(for: action, elementMap: elementMap, clipboardText: clipboardText)

        if isStandaloneTerminal(bundle: bundle, appName: appName) {
            if isPasteAction(action) {
                return "终端粘贴保护 · \(summary)"
            }
            switch action {
            case .typeText, .shortcut(.paste, _, _, _), .shortcut(_, .some, _, _), .shortcut(_, _, true, _):
                return "终端输入或提交 · \(summary)"
            case let .hotkey(key, mods, _):
                let k = key.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                if ["return", "enter", "v"].contains(k) || mods.isEmpty || mods.contains(.control) {
                    return "终端按键 · \(summary)"
                }
            default: break
            }
            return nil
        }

        if isIDE(bundle: bundle, appName: appName) {
            if hasTerminalTitleOrFocus(windowTitle: windowTitle) {
                if isPasteAction(action) {
                    return "IDE 集成终端粘贴保护 · \(summary)"
                }
                switch action {
                case .typeText, .shortcut(.paste, _, _, _), .shortcut(_, .some, _, _), .shortcut(_, _, true, _):
                    return "IDE 集成终端输入 · \(summary)"
                case let .hotkey(key, mods, _):
                    let k = key.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                    if ["return", "enter", "v"].contains(k) || mods.isEmpty || mods.contains(.control) {
                        return "IDE 集成终端按键 · \(summary)"
                    }
                default: break
                }
            } else {
                if isPasteAction(action) {
                    return "IDE 粘贴保护 · \(summary)"
                }
                switch action {
                case let .hotkey(key, _, _):
                    let k = key.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                    if k == "return" || k == "enter" {
                        return "IDE 终端提交保护 · \(summary)"
                    }
                case .shortcut(_, _, true, _):
                    return "IDE 终端提交保护 · \(summary)"
                case let .typeText(text, _), let .shortcut(_, text?, _, _):
                    if text.contains(where: \.isNewline) {
                        return "IDE 多行输入保护 · \(summary)"
                    }
                default: break
                }
            }
        }

        if isPasteAction(action) {
            if clipboardText?.contains(where: \.isNewline) == true {
                return "多行剪贴板粘贴保护 · \(summary)"
            }
            if crossApp {
                return "跨应用粘贴保护 · \(summary)"
            }
        }

        return nil
    }

    @MainActor static func batch(_ actions: [AssistantAction], screen: CompiledPerception) -> [AssistantAction] {
        guard screen.frameHash != nil else {
            return Array(actions.prefix(1))
        }
        var result: [AssistantAction] = []
        for action in actions.prefix(3) {
            guard ActionExecutor.highRiskReason(for: action, elementMap: screen.elementMap) == nil,
                  terminalOrPasteRisk(
                    action,
                    bundle: screen.bundleIdentifier,
                    appName: screen.appName,
                    windowTitle: screen.windowTitle,
                    elementMap: screen.elementMap
                  ) == nil,
                  !isPasteAction(action) else { break }
            switch action {
            case let .clickElement(id, .left, _) where result.isEmpty && screen.elementMap.element(for: id)?.kind == .input:
                result.append(action)
            case .typeText, .shortcut(.selectAll, nil, false, _):
                result.append(action)
            default: return result.isEmpty ? [action] : result
            }
        }
        return result.isEmpty ? Array(actions.prefix(1)) : result
    }

    private static func englishWordTokens(in text: String) -> [String] {
        text.split { !($0.isASCII && $0.isLetter) }.map(String.init)
    }

    private static func containsEnglishPhrase(_ phrases: [[String]], in tokens: [String]) -> Bool {
        guard !tokens.isEmpty else { return false }
        for phrase in phrases {
            let count = phrase.count
            guard count > 0, tokens.count >= count else { continue }
            if count == 1 {
                if tokens.contains(phrase[0]) { return true }
            } else {
                for start in 0...(tokens.count - count) where Array(tokens[start..<(start + count)]) == phrase {
                    return true
                }
            }
        }
        return false
    }

    private static func hasSafeNegationPrefix(_ normalized: String) -> Bool {
        if safeNegationChinesePrefixes.contains(where: { normalized.hasPrefix($0) }) {
            return true
        }
        for prefix in safeNegationEnglishPrefixes where normalized.hasPrefix(prefix) {
            if normalized.count == prefix.count { return true }
            let nextChar = normalized[normalized.index(normalized.startIndex, offsetBy: prefix.count)]
            if !(nextChar.isASCII && nextChar.isLetter) {
                return true
            }
        }
        return false
    }

    private static func containsDestructiveKeyword(normalized: String, tokens: [String]) -> Bool {
        destructiveChineseKeywords.contains(where: { normalized.contains($0) })
            || containsEnglishPhrase(destructiveEnglishPhrases, in: tokens)
    }

    private static func normalizedToken(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func pasteSummary(hotkeyLabel: String, submit: Bool, clipboardText: String?) -> String {
        var detail = hotkeyLabel
        if let clipboardText, !clipboardText.isEmpty {
            let lineCount = clipboardText.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
            if lineCount > 1 {
                detail += ", \(lineCount)行/\(clipboardText.count)字"
            } else {
                detail += ", \(clipboardText.count)字"
            }
        }
        return "粘贴内容(\(detail))\(submit ? "+回车" : "")"
    }

    private static func redactedPreview(_ raw: String, maxChars: Int) -> String {
        let collapsed = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return "(空)" }
        let lower = collapsed.lowercased()
        if sensitiveMarkers.contains(where: { lower.contains($0) }) || looksLikeOpaqueSecret(collapsed) {
            return "***"
        }
        guard collapsed.count > maxChars else { return collapsed }
        return String(collapsed.prefix(maxChars)) + "…"
    }

    private static func looksLikeOpaqueSecret(_ text: String) -> Bool {
        let words = text.split(separator: " ")
        return words.contains { token in
            token.count >= 20 && token.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == ".") }
        }
    }

    private static func formatHotkey(key: String, modifiers: [KeyModifier]) -> String {
        let modLabels = modifiers.map { mod -> String in
            switch mod {
            case .command: "⌘"
            case .shift: "⇧"
            case .option: "⌥"
            case .control: "⌃"
            }
        }
        return (modLabels + [key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()]).joined(separator: "+")
    }
}

enum ForegroundWindow {
    static func id(pid: pid_t) -> CGWindowID? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]]
        return list?.first { $0[kCGWindowOwnerPID as String] as? pid_t == pid &&
            $0[kCGWindowLayer as String] as? Int == 0 }?[kCGWindowNumber as String] as? CGWindowID
    }
}
