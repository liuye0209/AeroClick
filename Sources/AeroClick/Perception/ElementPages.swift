import AppKit
import os

// Only metadata is shared. The actual overflow lives exclusively on the planning snapshot.
struct ObservedFrame: Sendable, Equatable {
    static let latest = OSAllocatedUnfairLock<ObservedFrame?>(initialState: nil)
    let bundle: String?
    let window: CGWindowID?
    let hash: UInt64?
}

extension CompiledPerception {
    func ranked(for command: String) -> Self {
        guard !pool.isEmpty else { return self }
        var copy = self
        copy.pool = ElementRanker.rank(pool, intent: command) {
            ($0.layer, $0.enabled, $0.kind != .text, $0.label, $0.value)
        }
        return copy.showing(1)
    }

    func showing(_ number: Int) -> Self {
        var copy = self
        let start = (number - 1) * pageSize
        let items = Array(pool.dropFirst(start).prefix(pageSize))
        let omitted = pool.count - start - items.count
        let pages = (omitted + pageSize - 1) / pageSize
        let header = pool.count > pageSize
            ? "elements: shown=\(items.count) total=\(pool.count) omitted=\(omitted) overflowPages=\(pages) page=\(number)\n" : ""
        copy.elementMap = SoMElementMap(elements: items)
        copy.fusedElementCount = items.count
        copy.manifest = header + items.map(\.manifestToken).joined(separator: " | ")
        copy.estimatedTokens = AXTreeExtractor.estimateTokens(for: copy.manifest)
        return copy
    }

    func page(_ number: Int, bundle: String?, window: CGWindowID?, hash: UInt64?) -> Self? {
        guard bundle != nil, bundle == bundleIdentifier, window != nil, window == windowID,
              hash != nil, hash == frameHash, (2...8).contains(number),
              (number - 1) * pageSize < pool.count else { return nil }
        return showing(number)
    }

    @MainActor func foregroundPage(_ number: Int) -> Self? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let latest = ObservedFrame.latest.withLock({ $0 }),
              latest.bundle == bundleIdentifier, latest.window == windowID else { return nil }
        return page(number, bundle: app.bundleIdentifier,
                    window: ForegroundWindow.id(pid: app.processIdentifier), hash: latest.hash)
    }
}
