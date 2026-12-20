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

    static func risk(_ action: AssistantAction) -> String? {
        switch action {
        case let .openApp(name):
            let ids = AppAliasResolver.resolve(name).bundleIdentifiers
            return !ids.isEmpty && ids.allSatisfy { trustedApps.contains($0.lowercased()) } ? nil : "打开应用 \(name)"
        case let .openURL(raw):
            guard let url = LocalFastPath.sanitizeWebURL(raw) else { return nil } // Executor rejects invalid URLs.
            guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil,
                  sites.contains(url.host?.lowercased() ?? "") else { return "访问外站 \(url.host ?? "")" }
        case let .typeText(text, _), let .shortcut(_, text?, _, _):
            if text.contains(where: \.isNewline) { return "输入含换行" }
        default: break
        }
        return nil
    }

    static func terminalRisk(_ action: AssistantAction, bundle: String?) -> String? {
        guard let bundle, LocalCommandRouter.knownTerminalBundleIdentifiers.contains(where: {
            $0.caseInsensitiveCompare(bundle) == .orderedSame
        }) else { return nil }
        switch action {
        case .typeText, .shortcut(.paste, _, _, _), .shortcut(_, .some, _, _), .shortcut(_, _, true, _):
            return "终端输入或提交"
        case let .hotkey(key, mods, _):
            let k = key.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if ["return", "enter", "v"].contains(k) || mods.isEmpty || mods.contains(.control) {
                return "终端按键"
            }
        default: break
        }
        return nil
    }

    @MainActor static func batch(_ actions: [AssistantAction], screen: CompiledPerception) -> [AssistantAction] {
        var result: [AssistantAction] = []
        for action in actions.prefix(3) {
            guard ActionExecutor.highRiskReason(for: action, elementMap: screen.elementMap) == nil,
                  terminalRisk(action, bundle: screen.bundleIdentifier) == nil else { break }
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
}

enum ForegroundWindow {
    static func id(pid: pid_t) -> CGWindowID? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]]
        return list?.first { $0[kCGWindowOwnerPID as String] as? pid_t == pid &&
            $0[kCGWindowLayer as String] as? Int == 0 }?[kCGWindowNumber as String] as? CGWindowID
    }
}
