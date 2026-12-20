import Foundation

public struct TaskPlan: Sendable {
    enum Status: String { case `continue`, done, blocked }
    let status: Status
    let actions: [AssistantAction]
    var progress = ""
    var doneEvidence = ""
    var blockedReason = ""

    static func parse(_ raw: String) throws -> Self {
        let cleaned = PureActionJSONParser.stripMarkdownFences(from: raw)
        guard let object = (try? JSONSerialization.jsonObject(with: Data(cleaned.utf8))) as? [String: Any],
              let token = object["status"] as? String else {
            // Older action arrays may propose work but cannot certify completion.
            return Self(status: .continue, actions: try PureActionJSONParser.parse(raw))
        }
        guard let status = Status(rawValue: token),
              object["actions"] == nil || object["action"] == nil else {
            throw AIProviderError.invalidActionJSON("Invalid plan")
        }
        func field(_ key: String, limit: Int = 12) -> String {
            String((object[key] as? String ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(limit))
        }
        let items = object["actions"] ?? object["action"].map { [$0] } ?? []
        guard let list = items as? [[String: Any]], status == .continue || list.isEmpty else {
            throw AIProviderError.invalidActionJSON("Invalid terminal actions")
        }
        let data = try JSONSerialization.data(withJSONObject: list)
        let actions = try PureActionJSONParser.parse(String(decoding: data, as: UTF8.self))
        let evidence = field("doneEvidence")
        let reason = field("blockedReason", limit: 80)
        return Self(status: status == .done && evidence.isEmpty ? .continue : status, actions: actions,
                    progress: field("progress"), doneEvidence: evidence,
                    blockedReason: reason.isEmpty ? "缺少目标或需要选择" : reason)
    }
}

protocol StructuredPlanner: PureActionLLMProvider {}

extension StructuredPlanner {
    public func planActions(userCommand: String, perception: CompiledPerception,
                            optionalVisionJPEG: Data?) async throws -> [AssistantAction] {
        try await planTask(userCommand: userCommand, perception: perception, optionalVisionJPEG: optionalVisionJPEG).actions
    }
}
