import Foundation

public struct RecipeKey: Hashable, Codable, Sendable {
    public let bundleIdentifier: String
    public let normalizedIntent: String

    public init(bundleIdentifier: String, intent: String) {
        let cleanedBundle = bundleIdentifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        self.bundleIdentifier = cleanedBundle.isEmpty ? "*" : cleanedBundle
        self.normalizedIntent = Self.normalizeIntent(intent)
    }

    public static func normalizeIntent(_ raw: String) -> String {
        raw.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

public enum RecipeStep: Codable, Sendable, Equatable {
    case action(AssistantAction)
    case verifyOCRContains(String)
    case verifyFrontmostApp(String)
    case verifyWindowTitleContains(String)
}

public struct CachedRecipe: Codable, Sendable, Equatable {
    public let key: RecipeKey
    public let steps: [RecipeStep]
    public var hitCount: Int
    public var hudSummary: String?

    public init(
        key: RecipeKey,
        steps: [RecipeStep],
        hitCount: Int = 0,
        hudSummary: String? = nil
    ) {
        self.key = key
        self.steps = steps
        self.hitCount = max(0, hitCount)
        self.hudSummary = hudSummary
    }
}

public struct RecipeMatch: Sendable, Equatable {
    public let key: RecipeKey
    public let steps: [RecipeStep]
    public let parameters: [String: String]
    public let hudSummary: String

    public var actions: [AssistantAction] {
        steps.compactMap { step in
            if case let .action(action) = step { return action }
            return nil
        }
    }

    public var expectations: [ActionExpectation] {
        steps.compactMap { step in
            switch step {
            case .action:
                return nil
            case let .verifyOCRContains(text):
                return .ocrContains(text)
            case let .verifyFrontmostApp(app):
                return .frontmostApp(bundleIdentifierOrName: app)
            case let .verifyWindowTitleContains(title):
                return .windowTitleContains(title)
            }
        }
    }

    public init(
        key: RecipeKey,
        steps: [RecipeStep],
        parameters: [String: String] = [:],
        hudSummary: String
    ) {
        self.key = key
        self.steps = steps
        self.parameters = parameters
        self.hudSummary = hudSummary
    }
}

/// M4 local `BundleID + Normalized Intent` macro cache enabling 0-token replay verified locally by Vision OCR / foreground probe.
public struct RecipeCache: Codable, Sendable, Equatable {
    private var storage: [RecipeKey: CachedRecipe]

    public init(recipes: [CachedRecipe] = []) {
        var map: [RecipeKey: CachedRecipe] = [:]
        map.reserveCapacity(recipes.count)
        for recipe in recipes {
            map[recipe.key] = recipe
        }
        self.storage = map
    }

    /// Default cache seeded with built-in high-frequency parameterized templates (persisted cleanly as JSON).
    public static var withBuiltInRecipes: RecipeCache {
        let wechatTemplate = CachedRecipe(
            key: RecipeKey(bundleIdentifier: "com.tencent.xinWeChat", intent: "search_contact:{{contact}}"),
            steps: [
                .action(.openApp(nameOrBundleId: "WeChat")),
                .action(.wait(milliseconds: 350)),
                .action(.shortcut(.find, query: nil, submit: false)),
                .action(.wait(milliseconds: 120)),
                .action(.typeText("{{contact}}")),
                .action(.wait(milliseconds: 220)),
                .action(.hotkey(key: "return", modifiers: [])),
                .verifyOCRContains("{{contact}}"),
            ],
            hitCount: 0,
            hudSummary: "✓ 微信已搜索 {{contact}}"
        )
        return RecipeCache(recipes: [wechatTemplate])
    }

    public var count: Int {
        storage.count
    }

    public var allRecipes: [CachedRecipe] {
        Array(storage.values)
    }

    public func lookup(bundleIdentifier: String, intent: String) -> CachedRecipe? {
        let key = RecipeKey(bundleIdentifier: bundleIdentifier, intent: intent)
        return storage[key]
    }

    public mutating func store(_ recipe: CachedRecipe) {
        storage[recipe.key] = recipe
    }

    public mutating func recordHit(bundleIdentifier: String, intent: String) {
        let key = RecipeKey(bundleIdentifier: bundleIdentifier, intent: intent)
        storage[key]?.hitCount += 1
    }

    public mutating func recordHit(for key: RecipeKey) {
        storage[key]?.hitCount += 1
    }

    public mutating func remove(bundleIdentifier: String, intent: String) {
        let key = RecipeKey(bundleIdentifier: bundleIdentifier, intent: intent)
        storage.removeValue(forKey: key)
    }

    /// Matches an incoming transcript against exact cached recipes first, then built-in parameterized macros.
    public func match(transcript rawTranscript: String, activeBundleIdentifier: String?) -> RecipeMatch? {
        let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Exact bundle-scoped lookup
        if let bundleID = activeBundleIdentifier, !bundleID.isEmpty,
           let exact = lookup(bundleIdentifier: bundleID, intent: trimmed)
        {
            return RecipeMatch(
                key: exact.key,
                steps: exact.steps,
                parameters: [:],
                hudSummary: exact.hudSummary ?? "✓ 已回放配方"
            )
        }

        // 2. Global wildcard exact lookup
        if let globalExact = lookup(bundleIdentifier: "*", intent: trimmed) {
            return RecipeMatch(
                key: globalExact.key,
                steps: globalExact.steps,
                parameters: [:],
                hudSummary: globalExact.hudSummary ?? "✓ 已回放配方"
            )
        }

        // 3. Built-in parameterized macro: WeChat contact search (0-Token)
        if let contact = Self.extractWeChatSearchContact(
            from: trimmed,
            activeBundleIdentifier: activeBundleIdentifier
        ) {
            let templateKey = RecipeKey(bundleIdentifier: "com.tencent.xinWeChat", intent: "search_contact:{{contact}}")
            let params = ["contact": contact]
            if let persistedTemplate = storage[templateKey] {
                let expandedSteps = Self.substituteParameters(params, in: persistedTemplate.steps)
                let summary = Self.substituteParameters(params, in: persistedTemplate.hudSummary ?? "✓ 微信已搜索 {{contact}}")
                return RecipeMatch(
                    key: templateKey,
                    steps: expandedSteps,
                    parameters: params,
                    hudSummary: summary
                )
            }
            let defaultSteps: [RecipeStep] = [
                .action(.openApp(nameOrBundleId: "WeChat")),
                .action(.wait(milliseconds: 350)),
                .action(.shortcut(.find, query: nil, submit: false)),
                .action(.wait(milliseconds: 120)),
                .action(.typeText(contact)),
                .action(.wait(milliseconds: 220)),
                .action(.hotkey(key: "return", modifiers: [])),
                .verifyOCRContains(contact),
            ]
            return RecipeMatch(
                key: templateKey,
                steps: defaultSteps,
                parameters: params,
                hudSummary: "✓ 微信已搜索 \(contact)"
            )
        }

        return nil
    }

    // MARK: - Parameter Extraction & Substitution

    private static func extractWeChatSearchContact(
        from raw: String,
        activeBundleIdentifier: String?
    ) -> String? {
        let cleaned = stripTrailingPunctuation(raw)
        let lower = cleaned.lowercased()

        // Explicit WeChat contact search prefixes (works from any frontmost app)
        let explicitPrefixes: [String] = [
            "打开微信搜索联系人", "打开微信搜索", "打开微信搜一下", "打开微信搜", "打开微信找联系人", "打开微信找",
            "在微信里搜索", "在微信里搜", "在微信里找", "在微信中搜索", "在微信中搜", "在微信中找",
            "微信搜索联系人", "微信搜联系人", "微信找联系人", "微信搜索", "微信搜一下", "微信搜", "微信找", "微信联系",
            "wechat search ", "search wechat ", "open wechat and search ", "wechat find ",
        ]

        for prefix in explicitPrefixes {
            if lower.hasPrefix(prefix) {
                let remainder = String(cleaned.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let target = cleanContactToken(remainder)
                if !target.isEmpty {
                    return target
                }
            }
        }

        // Contextual prefixes when WeChat is already the frontmost application
        let isWeChatActive = activeBundleIdentifier?.caseInsensitiveCompare("com.tencent.xinWeChat") == .orderedSame
        if isWeChatActive {
            let contextualPrefixes: [String] = [
                "搜索联系人", "搜联系人", "找联系人", "搜一下", "搜索", "搜", "找", "联系", "search ", "find ",
            ]
            for prefix in contextualPrefixes {
                if lower.hasPrefix(prefix) {
                    let remainder = String(cleaned.dropFirst(prefix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let target = cleanContactToken(remainder)
                    if !target.isEmpty {
                        return target
                    }
                }
            }
        }

        return nil
    }

    private static func cleanContactToken(_ raw: String) -> String {
        var result = stripTrailingPunctuation(raw)
        let leadingNoise = ["一下", "联系人", "好友", "群聊", "：", ":"]
        for noise in leadingNoise where result.hasPrefix(noise) {
            result = String(result.dropFirst(noise.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }

    private static func stripTrailingPunctuation(_ text: String) -> String {
        let punctuation = CharacterSet(charactersIn: "。！？!?.,，；; ")
        return text.trimmingCharacters(in: punctuation)
    }

    private static func substituteParameters(_ params: [String: String], in text: String) -> String {
        var result = text
        for (key, value) in params {
            result = result.replacingOccurrences(of: "{{\(key)}}", with: value)
        }
        return result
    }

    private static func substituteParameters(_ params: [String: String], in steps: [RecipeStep]) -> [RecipeStep] {
        steps.map { step in
            switch step {
            case let .verifyOCRContains(text):
                return .verifyOCRContains(substituteParameters(params, in: text))
            case let .verifyFrontmostApp(app):
                return .verifyFrontmostApp(substituteParameters(params, in: app))
            case let .verifyWindowTitleContains(title):
                return .verifyWindowTitleContains(substituteParameters(params, in: title))
            case let .action(action):
                return .action(substituteParameters(params, in: action))
            }
        }
    }

    private static func substituteParameters(_ params: [String: String], in action: AssistantAction) -> AssistantAction {
        switch action {
        case let .openApp(target):
            return .openApp(nameOrBundleId: substituteParameters(params, in: target))
        case let .openURL(url):
            return .openURL(url: substituteParameters(params, in: url))
        case let .typeText(text, highRisk):
            return .typeText(substituteParameters(params, in: text), highRisk: highRisk)
        case let .shortcut(shortcut, query, submit, highRisk):
            let resolvedQuery = query.map { substituteParameters(params, in: $0) }
            return .shortcut(shortcut, query: resolvedQuery, submit: submit, highRisk: highRisk)
        case let .scrollUntilText(query, direction, at, maxSteps, settleMilliseconds):
            return .scrollUntilText(
                query: substituteParameters(params, in: query),
                direction: direction,
                at: at,
                maxSteps: maxSteps,
                settleMilliseconds: settleMilliseconds
            )
        default:
            return action
        }
    }
}

public enum RecipeCacheStoreError: Error, Sendable, Equatable {
    case ioFailed(String)
    case decodingFailed(String)
}

public enum RecipeCacheStore: Sendable {
    public static var defaultRecipesURL: URL {
        AppConfigStore.defaultConfigDirectoryURL
            .appendingPathComponent("recipes.json", isDirectory: false)
    }

    public static func load(from url: URL = defaultRecipesURL) throws -> RecipeCache {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .withBuiltInRecipes
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw RecipeCacheStoreError.ioFailed(error.localizedDescription)
        }
        do {
            return try JSONDecoder().decode(RecipeCache.self, from: data)
        } catch {
            throw RecipeCacheStoreError.decodingFailed(error.localizedDescription)
        }
    }

    @discardableResult
    public static func loadOrCreateDefault(at url: URL = defaultRecipesURL) throws -> RecipeCache {
        if !FileManager.default.fileExists(atPath: url.path) {
            let defaults = RecipeCache.withBuiltInRecipes
            try save(defaults, to: url)
            return defaults
        }
        return try load(from: url)
    }

    public static func save(_ cache: RecipeCache, to url: URL = defaultRecipesURL) throws {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(cache)
            try data.write(to: url, options: .atomic)
        } catch {
            throw RecipeCacheStoreError.ioFailed(error.localizedDescription)
        }
    }
}
