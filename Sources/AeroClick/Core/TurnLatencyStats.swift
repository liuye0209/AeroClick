import Foundation

struct TurnLatencyStats {
    private typealias Row = [String: String]
    private let rows: [Row]

    init(_ log: String) {
        rows = log.split(whereSeparator: \.isNewline).compactMap { line -> Row? in
            var text = String(line)
            if line.first(where: { !$0.isWhitespace }) == "{" {
                guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let message = (object["eventMessage"] ?? object["message"]) as? String else { return nil }
                text = message
            }
            guard let marker = text.range(of: "Turn timing ") else { return nil }
            var row: Row = [:]
            for field in text[marker.upperBound...].split(whereSeparator: \.isWhitespace) {
                let pair = field.split(separator: "=", maxSplits: 1)
                if pair.count == 2 { row[String(pair[0])] = String(pair[1]) }
            }
            return row.isEmpty ? nil : row
        }
    }

    static func percentile(_ values: [Double], _ fraction: Double) -> Double? {
        guard !values.isEmpty, (0...1).contains(fraction) else { return nil }
        return values.sorted()[max(0, Int(ceil(Double(values.count) * fraction)) - 1)]
    }

    private func numbers(_ row: Row, _ key: String) -> [Double] {
        (row[key] ?? "").split(separator: ">").compactMap { token in
            guard let value = Double(token), value.isFinite, value >= 0 else { return nil }
            return value
        }
    }

    func samples(_ key: String) -> [Double] { rows.flatMap { numbers($0, key) } }

    private func format(_ value: Double?) -> String {
        value.map { String(format: "%.2f", $0) } ?? "—"
    }

    private func rate(_ hits: Int, _ total: Int) -> String {
        total > 0 ? String(format: "%.1f%%", Double(hits) * 100 / Double(total)) : "—"
    }

    var markdown: String {
        var lines = ["# AeroClick 延迟（\(rows.count) 轮）", "",
                     "| 阶段 (ms) | 样本 | 所属轮成功率 | p50 | p95 | max |",
                     "|---|---:|---:|---:|---:|---:|"]
        for key in ["audioStopMs", "sttTotalMs", "recordingMs", "processingMs", "confirmationMs", "perceptionMs", "llmTTFBMs",
                    "llmMs", "actionMs", "totalMs", "llmAttemptMs", "llmPlanMs"] {
            let data = samples(key)
            let known = rows.filter { !numbers($0, key).isEmpty && $0["turnOutcome"] != nil }
            let success = rate(known.filter { $0["turnOutcome"] == "success" }.count, known.count)
            let values = [Self.percentile(data, 0.5), Self.percentile(data, 0.95), data.max()]
            lines.append("| \(key) | \(data.count) | \(success) | " + values.map(format).joined(separator: " | ") + " |")
        }
        lines.append("\ntotalMs 从停录到结束，含确认等待。processingMs 扣除确认等待，recordingMs 单列。")
        lines.append("\n平均用量 " + ["promptTokens","thoughtTokens","outputTokens"].map { key in
            let data = samples(key)
            return key + "=" + format(data.isEmpty ? nil : data.reduce(0,+) / Double(data.count))
        }.joined(separator: "，"))
        lines.append("\n默认规划预算为单次 6s、总计 14s。")
        let attempts = samples("llmAttemptMs")
        let plans = samples("llmPlanMs")
        let legacy = rows.filter { $0["llmAttemptCount"] == "1" }.flatMap { numbers($0, "llmMs") }
        if let p95 = Self.percentile(attempts.isEmpty ? legacy : attempts, 0.95),
           let plan = Self.percentile(plans.isEmpty ? legacy : plans, 0.95) {
            let cap = min(6, max(5, ceil(p95 * 1.25 / 1000)))
            let total = min(14, max(12, ceil(plan * 1.25 / 1000)))
            lines.append("建议单次 \(format(cap))s、总计 \(format(total))s。按 p95 加 25% 向上取整，限制在单次 5–6s、总计 12–14s。")
            if min(attempts.count, plans.count) < 20 { lines.append("样本不足 20 次，仅供参考。") }
        } else {
            lines.append("缺少可区分的规划样本，暂保留默认预算。")
        }
        return lines.joined(separator: "\n")
    }
}
