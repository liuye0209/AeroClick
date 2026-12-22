import AppKit
import ApplicationServices

struct WeChatDraft: Equatable, Sendable {
    let contact: String
    let message: String

    static func parse(_ text: String) -> Self? {
        let command = text.hasPrefix("给") ? text : LocalFastPath.stripPolitePrefixes(text)
        let patterns = [
            #"^(?:打开\s*)?微信\s*[，,]?\s*给\s*(.+?)\s*发(?:送)?(?:消息说|消息|信息说|信息)?\s*[：:]?\s*([\s\S]*)$"#,
            #"^给\s*(.+?)\s*发微信\s*[：:]?\s*([\s\S]*)$"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
                  let name = Range(match.range(at: 1), in: command),
                  let body = Range(match.range(at: 2), in: command) else { continue }
            return Self(contact: String(command[name]), message: String(command[body]))
        }
        return nil
    }
}

enum WeChatBlock: String, Error {
    case unsafeMode, invalidDraft, activation, focus, noResults, ambiguous, notContact, wrongChat, input
}

struct WeChatRow: Sendable {
    let name: String
    let category: String
    let selected: Bool

    static func validate(_ rows: [Self], contact: String) throws {
        guard !rows.isEmpty else { throw WeChatBlock.noResults }
        let matches = rows.filter { $0.name == contact }
        guard matches.count == 1, let row = matches.first else { throw WeChatBlock.ambiguous }
        guard row.selected, rows.filter(\.selected).count == 1,
              ["联系人", "好友", "Contact", "Contacts"].contains(row.category) else {
            throw WeChatBlock.notContact
        }
    }
}

enum WeChatStep: Sendable {
    case find, search(String), enter(String), draft(String, String)
}

typealias TurnCheck = @MainActor @Sendable () throws -> Void

protocol WeChatUI: Sendable {
    func perform(_ step: WeChatStep, check: @escaping TurnCheck) async throws
}

/// AX reads run off the main actor. Only the search field and its associated
/// result list are inspected. Never infer identity from visible chat text.
actor WeChatAX: WeChatUI {
    static let bundle = "com.tencent.xinWeChat"
    private var pid: pid_t?

    private func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, 0.15)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    private func element(_ parent: AXUIElement, _ key: String) throws -> AXUIElement {
        guard let raw = attribute(parent, key), CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            throw WeChatBlock.focus
        }
        return raw as! AXUIElement
    }

    private func string(_ element: AXUIElement, _ key: String) -> String? {
        attribute(element, key) as? String
    }

    private func rowsOrChildren(of list: AXUIElement) -> [AXUIElement]? {
        // Keep AX reads actor-isolated without capturing list in a nil-coalescing autoclosure.
        if let rows = attribute(list, "AXRows") {
            return rows as? [AXUIElement]
        }
        return attribute(list, "AXChildren") as? [AXUIElement]
    }

    private func verifyResults(_ search: AXUIElement, contact: String) throws {
        var candidates = attribute(search, "AXLinkedUIElements") as? [AXUIElement] ?? []
        if candidates.isEmpty {
            let siblings = attribute(try element(search, "AXParent"), "AXChildren") as? [AXUIElement] ?? []
            guard siblings.count <= 24 else { throw WeChatBlock.ambiguous }
            for sibling in siblings {
                if let description = string(sibling, "AXDescription"),
                   ["搜索结果", "Search Results"].contains(description) {
                    candidates.append(sibling)
                }
            }
        }
        guard candidates.count == 1, let list = candidates.first,
              ["AXList", "AXTable", "AXOutline"].contains(string(list, "AXRole") ?? ""),
              let rows = rowsOrChildren(of: list),
              rows.count <= 24 else { throw WeChatBlock.ambiguous }
        var snapshot: [WeChatRow] = []
        for row in rows {
            try Task.checkCancellation()
            guard let title = string(row, "AXTitle"), !title.isEmpty,
                  let selected = attribute(row, "AXSelected") as? Bool,
                  let category = string(row, "AXDescription") else { throw WeChatBlock.ambiguous }
            snapshot.append(WeChatRow(name: title, category: category, selected: selected))
        }
        try WeChatRow.validate(snapshot, contact: contact)
        guard let index = snapshot.firstIndex(where: \.selected),
              let latest = rowsOrChildren(of: list),
              rows.count == latest.count else { throw WeChatBlock.ambiguous }
        for i in rows.indices {
            guard CFEqual(rows[i], latest[i]) else { throw WeChatBlock.ambiguous }
        }
        guard attribute(rows[index], "AXSelected") as? Bool == true,
              string(rows[index], "AXTitle") == contact,
              string(rows[index], "AXDescription") == snapshot[index].category,
              string(search, "AXValue") == contact else { throw WeChatBlock.ambiguous }
    }

    @MainActor private static func foreground() throws -> pid_t {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == bundle else { throw WeChatBlock.activation }
        return app.processIdentifier
    }

    func perform(_ step: WeChatStep, check: @escaping TurnCheck) async throws {
        let front = try await Self.foreground()
        if case .find = step { pid = front }
        guard pid == front else { throw WeChatBlock.activation }
        let app = AXUIElementCreateApplication(front)
        let field = try element(app, "AXFocusedUIElement")
        let role = string(field, "AXRole")
        switch step {
        case .find: break
        case .search, .enter:
            guard role == "AXTextField", string(field, "AXSubrole") == "AXSearchField" else {
                throw WeChatBlock.focus
            }
            if case .enter(let contact) = step {
                guard string(field, "AXValue") == contact else { throw WeChatBlock.focus }
                try verifyResults(field, contact: contact)
            }
        case .draft(let contact, _):
            let window = try element(app, "AXFocusedWindow")
            guard role == "AXTextArea", string(field, "AXValue") == "",
                  CFEqual(try element(field, "AXWindow"), window),
                  string(window, "AXTitle") == contact else { throw WeChatBlock.wrongChat }
        }

        guard CFEqual(try element(app, "AXFocusedUIElement"), field) else { throw WeChatBlock.focus }
        try await MainActor.run {
            try check()
            guard try Self.foreground() == front else { throw WeChatBlock.activation }
        }
        try Task.checkCancellation()
        switch step {
        case .find, .enter:
            let key: CGKeyCode
            let flags: CGEventFlags
            if case .find = step { key = 3; flags = .maskCommand }
            else { key = 36; flags = [] }
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false) else {
                throw WeChatBlock.input
            }
            down.flags = flags
            up.flags = flags
            down.postToPid(front)
            up.postToPid(front)
        case .search(let text), .draft(_, let text):
            // Set this exact field, never paste or synthesize newline keystrokes.
            guard AXUIElementSetAttributeValue(field, "AXValue" as CFString, text as CFString) == .success,
                  string(field, "AXValue") == text else { throw WeChatBlock.input }
        }
    }
}
