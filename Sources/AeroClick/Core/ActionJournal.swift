import Foundation

/// Session-only summaries. Never retain transcripts, typed text, URLs or UI labels.
@MainActor final class ActionJournal {
    static let shared = ActionJournal()
    private(set) var entries: [String] = []

    func record(_ step: Int, _ action: AssistantAction) {
        entries.append("\(Date.now.formatted(date: .omitted, time: .standard))  [第\(step)步] \(Self.label(action))")
        if entries.count > 50 { entries.removeFirst() }
    }

    static func label(_ action: AssistantAction) -> String {
        switch action {
        case .quitApp: "退出应用"
        case .openApp: "打开应用"
        case .openURL: "打开网页"
        case .typeText: "输入文字"
        case .shortcut, .hotkey: "使用快捷键"
        case .clickElement, .click, .clickAtPointer, .doubleClick: "点击目标"
        case .scroll, .scrollStep, .scrollUntilText: "滚动查找"
        case .wait: "等待界面"
        default: "执行操作"
        }
    }
}
