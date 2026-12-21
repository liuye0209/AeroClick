#!/usr/bin/swift
import Foundation

// Swift script mode compiles one source. Feed the production Swift files and driver to
// the same toolchain over stdin, keeping log data and paths out of the source.
guard CommandLine.arguments.count == 2 else {
    print("用法 swift scripts/bench_latency.swift <logfile> 或 --local-perception-bench")
    exit(2)
}
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let files = ["Core/TurnLatencyStats.swift", "Perception/ElementRanker.swift"]
let source = try files.map {
    try String(contentsOf: root.appendingPathComponent("Sources/AeroClick/" + $0), encoding: .utf8)
}.joined(separator: "\n")
let driver = #"""

let argument = CommandLine.arguments[1]
if argument == "--local-perception-bench" {
    let items: [ElementRanker.Fields] = (0..<450).map { i in
        let layer = i == 449 ? "sheet" : (i < 100 ? "toolbar" : "main")
        return (layer, i % 8 != 0, i % 3 != 0, "控件 \(i) Save", "选项\(i)")
    }
    var samples = [Double]()
    for i in 0..<210 {
        let command = "点击选项\(i) Save"
        let start = ContinuousClock.now
        let sorted = ElementRanker.rank(items, intent: command) { $0 }
        let elapsed = start.duration(to: .now).components
        precondition(sorted.count == 450 && sorted.first?.layer == "sheet")
        if i >= 10 {
            samples.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
        }
    }
    print(String(format: "ElementRanker 450 元素，200 次，p50 %.3f ms，p95 %.3f ms",
                 TurnLatencyStats.percentile(samples, 0.5)!, TurnLatencyStats.percentile(samples, 0.95)!))
} else if let log = try? String(contentsOfFile: argument, encoding: .utf8) {
    print(TurnLatencyStats(log).markdown)
} else {
    print("无法读取 UTF-8 日志")
    exit(1)
}
"""#
let compiler = Process()
compiler.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
compiler.arguments = ["-O", "-", CommandLine.arguments[1]]
let input = Pipe()
compiler.standardInput = input
try compiler.run()
try input.fileHandleForWriting.write(contentsOf: Data((source + "\n" + driver).utf8))
try input.fileHandleForWriting.close()
compiler.waitUntilExit()
exit(compiler.terminationStatus)
