import AppKit
import Foundation

public enum AppAdapterBrowser: String, Codable, Sendable, Equatable {
    case safari
    case chrome

    public var macOSApplicationName: String {
        switch self {
        case .safari: return "Safari"
        case .chrome: return "Google Chrome"
        }
    }

    public var bundleIdentifier: String {
        switch self {
        case .safari: return "com.apple.Safari"
        case .chrome: return "com.google.Chrome"
        }
    }
}

public enum AppAdapterCommand: Codable, Sendable, Equatable {
    case browserNewTab(browser: AppAdapterBrowser, url: String?)
    case browserSearch(browser: AppAdapterBrowser, query: String)
    case finderOpenFolder(path: String)
    case notesCreate(title: String, body: String)
    case runShortcut(name: String, input: String?)

    public var adapterName: String {
        switch self {
        case .browserNewTab: return "browser_new_tab"
        case .browserSearch: return "browser_search"
        case .finderOpenFolder: return "finder_open_folder"
        case .notesCreate: return "notes_create"
        case .runShortcut: return "run_shortcut"
        }
    }
}

public protocol AppAdapterNativeOpening: Sendable {
    func openURL(_ url: URL, in browser: AppAdapterBrowser) -> Bool
    func openFolder(at path: String) -> Bool
}

/// Non-blocking native `NSWorkspace` opener that avoids `/usr/bin/osascript` AppleEvent stalls
/// for browser URL/search and Finder folder commands.
public struct NSWorkspaceAdapterOpener: AppAdapterNativeOpening {
    public init() {}

    public func openURL(_ url: URL, in browser: AppAdapterBrowser) -> Bool {
        let workspace = NSWorkspace.shared
        guard let appURL = workspace.urlForApplication(withBundleIdentifier: browser.bundleIdentifier) else {
            return false
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        workspace.open([url], withApplicationAt: appURL, configuration: config, completionHandler: nil)
        return true
    }

    public func openFolder(at path: String) -> Bool {
        let expanded = NSString(string: path).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            return false
        }
        return NSWorkspace.shared.open(URL(fileURLWithPath: expanded, isDirectory: true))
    }
}

public struct AppAdapterMatch: Sendable, Equatable {
    public let command: AppAdapterCommand
    public let hudSummary: String

    public init(command: AppAdapterCommand, hudSummary: String) {
        self.command = command
        self.hudSummary = hudSummary
    }
}

struct AdapterNotStarted: Error {}

public enum AppAdapterError: Error, Sendable, Equatable {
    case processFailed(String)
    case timedOut
}

public protocol AppAdapterProcessRunning: Sendable {
    func run(
        executablePath: String,
        arguments: [String],
        stdinData: Data?,
        timeoutSeconds: Int
    ) async throws -> String
}

/// Non-blocking, cancellable local subprocess runner for `/usr/bin/osascript` and `/usr/bin/shortcuts`.
/// Never blocks Swift's cooperative thread pool with `DispatchSemaphore.wait` or `waitUntilExit()`.
public struct LocalSubprocessRunner: AppAdapterProcessRunning {
    private static let ioQueue = DispatchQueue(label: "com.local.aeroclick.appadapter.subprocess", qos: .userInitiated)

    private final class ProcessExecutionController: @unchecked Sendable {
        private let lock = NSLock()
        private let process = Process()
        private let stdoutPipe = Pipe()
        private let stderrPipe = Pipe()
        private let stdinPipe = Pipe()
        private var stdoutData = Data()
        private var stderrData = Data()
        private var continuation: CheckedContinuation<String, Error>?
        private var timeoutWorkItem: DispatchWorkItem?
        private var finished = false
        private var cancelledBeforeStart = false

        func start(
            executablePath: String,
            arguments: [String],
            stdinData: Data?,
            timeoutInterval: TimeInterval,
            continuation: CheckedContinuation<String, Error>
        ) {
            lock.lock()
            if cancelledBeforeStart {
                finished = true
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
            lock.unlock()

            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            process.standardInput = stdinPipe

            stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                guard !chunk.isEmpty, let self else { return }
                self.lock.lock()
                self.stdoutData.append(chunk)
                self.lock.unlock()
            }

            stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                guard !chunk.isEmpty, let self else { return }
                self.lock.lock()
                self.stderrData.append(chunk)
                self.lock.unlock()
            }

            process.terminationHandler = { [weak self] proc in
                self?.handleTermination(status: proc.terminationStatus)
            }

            do {
                try process.run()
            } catch {
                cleanupHandlers()
                resumeOnce(with: .failure(AdapterNotStarted()))
                return
            }

            if let stdinData, !stdinData.isEmpty {
                stdinPipe.fileHandleForWriting.write(stdinData)
            }
            try? stdinPipe.fileHandleForWriting.close()

            let clampedTimeout = max(0.05, timeoutInterval)
            let workItem = DispatchWorkItem { [weak self] in
                self?.handleTimeout()
            }
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            timeoutWorkItem = workItem
            lock.unlock()
            LocalSubprocessRunner.ioQueue.asyncAfter(deadline: .now() + clampedTimeout, execute: workItem)
        }

        func cancel() {
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            cancelledBeforeStart = true
            let running = process.isRunning
            lock.unlock()

            if running {
                process.terminate()
            }
            cleanupHandlers()
            resumeOnce(with: .failure(CancellationError()))
        }

        private func handleTimeout() {
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            let running = process.isRunning
            lock.unlock()

            if running {
                process.terminate()
            }
            cleanupHandlers()
            resumeOnce(with: .failure(AppAdapterError.timedOut))
        }

        private func handleTermination(status: Int32) {
            cleanupHandlers()
            let trailingOut = stdoutPipe.fileHandleForReading.availableData
            let trailingErr = stderrPipe.fileHandleForReading.availableData

            lock.lock()
            if !trailingOut.isEmpty { stdoutData.append(trailingOut) }
            if !trailingErr.isEmpty { stderrData.append(trailingErr) }
            let finalOut = stdoutData
            let finalErr = stderrData
            lock.unlock()

            if status == 0 {
                resumeOnce(with: .success(String(data: finalOut, encoding: .utf8) ?? ""))
            } else {
                let message = String(data: finalErr, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .nonEmptyOrFallback("exit \(status)")
                    ?? "exit \(status)"
                resumeOnce(with: .failure(AppAdapterError.processFailed(message)))
            }
        }

        private func cleanupHandlers() {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
        }

        private func resumeOnce(with result: Result<String, Error>) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let workItem = timeoutWorkItem
            timeoutWorkItem = nil
            let cont = continuation
            continuation = nil
            lock.unlock()

            workItem?.cancel()
            cont?.resume(with: result)
        }
    }

    public init() {}

    public func run(
        executablePath: String,
        arguments: [String],
        stdinData: Data?,
        timeoutSeconds: Int
    ) async throws -> String {
        try await run(
            executablePath: executablePath,
            arguments: arguments,
            stdinData: stdinData,
            timeoutInterval: TimeInterval(max(1, timeoutSeconds))
        )
    }

    public func run(
        executablePath: String,
        arguments: [String],
        stdinData: Data?,
        timeoutInterval: TimeInterval
    ) async throws -> String {
        let controller = ProcessExecutionController()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                controller.start(
                    executablePath: executablePath,
                    arguments: arguments,
                    stdinData: stdinData,
                    timeoutInterval: timeoutInterval,
                    continuation: continuation
                )
            }
        } onCancel: {
            controller.cancel()
        }
    }
}

private extension String {
    func nonEmptyOrFallback(_ fallback: String) -> String {
        isEmpty ? fallback : self
    }
}

/// Zero-install lightweight adapter translating high-frequency macOS intents into
/// `/usr/bin/osascript` or `/usr/bin/shortcuts` invocations (0 LLM tokens).
public enum AppAdapter: Sendable {
    public struct ProcessInvocation: Sendable, Equatable {
        public let executablePath: String
        public let arguments: [String]
        public let stdinData: Data?
    }

    public static func match(
        transcript rawTranscript: String,
        activeBundleIdentifier: String? = nil
    ) -> AppAdapterMatch? {
        let trimmed = rawTranscript
            .trimmingCharacters(in: CharacterSet(charactersIn: "。！？!?.,，；; \t\n\r"))
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        // 1. Shortcuts (`运行快捷指令 <name>` / `run shortcut <name>`)
        let shortcutPrefixes = ["运行快捷指令", "执行快捷指令", "调用快捷指令", "打开快捷指令", "run shortcut ", "execute shortcut "]
        for prefix in shortcutPrefixes where lower.hasPrefix(prefix) {
            let name = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                return AppAdapterMatch(
                    command: .runShortcut(name: name, input: nil),
                    hudSummary: "✓ 已运行快捷指令 \(name)"
                )
            }
        }

        // 2. Notes quick create (`新建备忘录 <text>` / `备忘录记一下 <text>`)
        let notesPrefixes = ["新建备忘录", "创建备忘录", "备忘录记一下", "记一条备忘录", "记个备忘录", "new note ", "create note "]
        for prefix in notesPrefixes where lower.hasPrefix(prefix) {
            let content = String(trimmed.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: " ：:\t"))
            if !content.isEmpty {
                let firstLine = content.components(separatedBy: .newlines).first ?? content
                let title = String(firstLine.prefix(40))
                return AppAdapterMatch(
                    command: .notesCreate(title: title, body: content),
                    hudSummary: "✓ 已写入备忘录"
                )
            }
        }

        // 3. Safari / Chrome new tab & search
        if let browserMatch = matchBrowserCommand(trimmed: trimmed, lower: lower, activeBundleIdentifier: activeBundleIdentifier) {
            return browserMatch
        }

        // 4. Finder well-known folders
        if let finderMatch = matchFinderFolder(lower: lower) {
            return finderMatch
        }

        return nil
    }

    public static func buildProcessInvocation(for command: AppAdapterCommand) -> ProcessInvocation {
        switch command {
        case let .browserNewTab(browser, url):
            let script = browserNewTabAppleScript(browser: browser, url: url)
            return ProcessInvocation(executablePath: "/usr/bin/osascript", arguments: ["-e", script], stdinData: nil)

        case let .browserSearch(browser, query):
            let searchURL = Self.browserSearchURLString(for: query)
            let script = browserNewTabAppleScript(browser: browser, url: searchURL)
            return ProcessInvocation(executablePath: "/usr/bin/osascript", arguments: ["-e", script], stdinData: nil)

        case let .finderOpenFolder(path):
            let expanded = NSString(string: path).expandingTildeInPath
            let escaped = escapeAppleScriptString(expanded)
            let script = """
            tell application "Finder"
                activate
                open (POSIX file "\(escaped)" as alias)
            end tell
            """
            return ProcessInvocation(executablePath: "/usr/bin/osascript", arguments: ["-e", script], stdinData: nil)

        case let .notesCreate(title, body):
            let escapedTitle = escapeAppleScriptString(title)
            let escapedBody = escapeAppleScriptString(body)
            let script = """
            tell application "Notes"
                activate
                make new note at folder "Notes" with properties {name:"\(escapedTitle)", body:"\(escapedBody)"}
            end tell
            """
            return ProcessInvocation(executablePath: "/usr/bin/osascript", arguments: ["-e", script], stdinData: nil)

        case let .runShortcut(name, input):
            let stdin = input.map { Data($0.utf8) }
            return ProcessInvocation(executablePath: "/usr/bin/shortcuts", arguments: ["run", name], stdinData: stdin)
        }
    }

    public static func browserSearchURLString(for query: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?")
        let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed) ?? query
        return "https://www.google.com/search?q=\(encoded)"
    }

    public static func escapeAppleScriptString(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    // MARK: - Private Helpers

    private static func browserNewTabAppleScript(browser: AppAdapterBrowser, url: String?) -> String {
        switch browser {
        case .safari:
            if let url, !url.isEmpty {
                let escapedURL = escapeAppleScriptString(url)
                return """
                tell application "Safari"
                    activate
                    if (count of windows) = 0 then
                        make new document with properties {URL:"\(escapedURL)"}
                    else
                        tell front window to set current tab to (make new tab with properties {URL:"\(escapedURL)"})
                    end if
                end tell
                """
            }
            return """
            tell application "Safari"
                activate
                if (count of windows) = 0 then
                    make new document
                else
                    tell front window to set current tab to (make new tab)
                end if
            end tell
            """

        case .chrome:
            if let url, !url.isEmpty {
                let escapedURL = escapeAppleScriptString(url)
                return """
                tell application "Google Chrome"
                    activate
                    if (count of windows) = 0 then
                        make new window
                        set URL of active tab of front window to "\(escapedURL)"
                    else
                        tell front window to make new tab with properties {URL:"\(escapedURL)"}
                    end if
                end tell
                """
            }
            return """
            tell application "Google Chrome"
                activate
                if (count of windows) = 0 then
                    make new window
                else
                    tell front window to make new tab
                end if
            end tell
            """
        }
    }

    private static func matchBrowserCommand(
        trimmed: String,
        lower: String,
        activeBundleIdentifier: String?
    ) -> AppAdapterMatch? {
        let explicitSafari = lower.hasPrefix("safari") || lower.hasPrefix("用safari") || lower.hasPrefix("用 safari") || lower.hasPrefix("在safari") || lower.hasPrefix("在 safari")
        let explicitChrome = lower.hasPrefix("chrome") || lower.hasPrefix("谷歌浏览器") || lower.hasPrefix("谷歌") || lower.hasPrefix("用chrome") || lower.hasPrefix("用 chrome") || lower.hasPrefix("在chrome") || lower.hasPrefix("在 chrome")

        let browser: AppAdapterBrowser
        if explicitSafari {
            browser = .safari
        } else if explicitChrome {
            browser = .chrome
        } else if activeBundleIdentifier?.caseInsensitiveCompare("com.apple.Safari") == .orderedSame {
            browser = .safari
        } else if activeBundleIdentifier?.caseInsensitiveCompare("com.google.Chrome") == .orderedSame {
            browser = .chrome
        } else {
            return nil
        }

        // New tab: only handle via AppAdapter when user explicitly names a browser
        // (plain "新建标签页" in an active browser yields to LocalCommandRouter's instant Cmd+T).
        if (explicitSafari || explicitChrome),
           (lower.contains("新建标签页") || lower.contains("新标签页") || lower.contains("new tab"))
        {
            return AppAdapterMatch(
                command: .browserNewTab(browser: browser, url: nil),
                hudSummary: "✓ \(browser.macOSApplicationName) 已新建标签页"
            )
        }

        // Browser search
        guard !LocalFastPath.scopedSearch(trimmed), trimmed != "搜一下" else { return nil }
        let searchMarkers = ["搜索", "搜一下", "搜", "search "]
        for marker in searchMarkers {
            if let range = lower.range(of: marker) {
                let offset = lower.distance(from: lower.startIndex, to: range.upperBound)
                let idx = trimmed.index(trimmed.startIndex, offsetBy: offset)
                let query = String(trimmed[idx...]).trimmingCharacters(in: CharacterSet(charactersIn: " ：:\t"))
                if !query.isEmpty {
                    return AppAdapterMatch(
                        command: .browserSearch(browser: browser, query: query),
                        hudSummary: "✓ \(browser.macOSApplicationName) 已搜索"
                    )
                }
            }
        }

        return nil
    }

    private static func matchFinderFolder(lower: String) -> AppAdapterMatch? {
        let mappings: [([String], String, String)] = [
            (["打开下载文件夹", "在访达打开下载", "打开下载目录", "open downloads"], "~/Downloads", "下载"),
            (["打开桌面文件夹", "在访达打开桌面", "打开桌面", "open desktop"], "~/Desktop", "桌面"),
            (["打开文稿文件夹", "在访达打开文稿", "打开文稿", "open documents"], "~/Documents", "文稿"),
        ]
        for (patterns, path, label) in mappings {
            if patterns.contains(lower) {
                return AppAdapterMatch(
                    command: .finderOpenFolder(path: path),
                    hudSummary: "✓ 访达已打开\(label)"
                )
            }
        }
        return nil
    }
}

public struct AppAdapterExecutor: Sendable {
    public static let defaultTimeoutSeconds = 3

    private let runner: any AppAdapterProcessRunning
    private let nativeOpener: (any AppAdapterNativeOpening)?
    private let timeoutSeconds: Int

    public init(
        runner: any AppAdapterProcessRunning = LocalSubprocessRunner(),
        nativeOpener: (any AppAdapterNativeOpening)? = NSWorkspaceAdapterOpener(),
        timeoutSeconds: Int = AppAdapterExecutor.defaultTimeoutSeconds
    ) {
        self.runner = runner
        self.nativeOpener = nativeOpener
        self.timeoutSeconds = max(1, timeoutSeconds)
    }

    @discardableResult
    public func execute(_ command: AppAdapterCommand) async throws -> String {
        if let nativeOpener {
            switch command {
            case let .browserSearch(browser, query):
                if let url = URL(string: AppAdapter.browserSearchURLString(for: query)),
                   nativeOpener.openURL(url, in: browser)
                {
                    return "opened_native"
                }
            case let .browserNewTab(browser, rawURL):
                if let rawURL, !rawURL.isEmpty,
                   let url = URL(string: rawURL),
                   nativeOpener.openURL(url, in: browser)
                {
                    return "opened_native"
                }
            case let .finderOpenFolder(path):
                if nativeOpener.openFolder(at: path) {
                    return "opened_native"
                }
            case .notesCreate, .runShortcut:
                break
            }
        }

        let invocation = AppAdapter.buildProcessInvocation(for: command)
        return try await runner.run(
            executablePath: invocation.executablePath,
            arguments: invocation.arguments,
            stdinData: invocation.stdinData,
            timeoutSeconds: timeoutSeconds
        )
    }
}
