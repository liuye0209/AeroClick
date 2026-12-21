import Foundation

enum ElementRanker {
    static func layer(_ role: String, parent: String) -> String {
        if tier(parent) == 2 { return parent }
        switch role {
        case "AXDialog", "AXSystemDialog", "AXModal", "AXAlert": return "modal"
        case "AXSheet": return "sheet"
        case "AXPopover": return "popover"
        case "AXToolbar": return "toolbar"
        case "AXSidebar", "AXSourceList": return "sidebar"
        case "AXMenuBar", "AXMenuBarItem": return "menubar"
        default: return parent
        }
    }

    private static func tier(_ layer: String) -> Int {
        switch layer {
        case "modal", "sheet", "popover": 2
        case "main": 1
        default: 0
        }
    }

    typealias Fields = (layer: String, enabled: Bool, actionable: Bool, label: String, value: String?)

    static func rank<T>(_ items: [T], intent: String, fields: (T) -> Fields) -> [T] {
        let query = intent.lowercased()
        let words = query.split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= 2 }
        let pairs = Set(zip(query, query.dropFirst()).compactMap { a, b -> String? in
            guard !a.isASCII, !b.isASCII, a.isLetter, b.isLetter else { return nil }
            return String([a, b])
        })
        func match(_ raw: String) -> Int {
            guard !query.isEmpty, !raw.isEmpty else { return 0 }
            let text = raw.lowercased()
            if query.contains(text) { return 30 + min(32, text.count) }
            if words.contains(where: { text.contains($0) }) { return 25 }
            if !pairs.isEmpty && zip(text, text.dropFirst()).contains(where: { a, b in
                !a.isASCII && !b.isASCII && pairs.contains(String([a, b]))
            }) { return 15 }
            return 0
        }
        // Swift's stable sort preserves reading order on ties.
        return items.map { item in
            let f = fields(item)
            let relevance = max(match(f.label), match(f.value ?? ""))
            let weight = f.enabled ? (f.actionable ? 40 : 0) : -80
            return (item, tier(f.layer) * 200 + weight + relevance)
        }.sorted { $0.1 > $1.1 }.map { $0.0 }
    }
}
