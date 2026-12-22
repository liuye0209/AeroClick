import AppKit
import Foundation
import OSLog

public enum DiagnosticSection: String, Codable, Sendable, Equatable, CaseIterable {
    case env
    case mic
    case stt
    case act

    public var displayTitle: String {
        switch self {
        case .env: return "0 · 身份与环境 (diag/env)"
        case .mic: return "2 · 收音自检 (diag/mic)"
        case .stt: return "3 · 转写自检 (diag/stt)"
        case .act: return "4 · 感知与执行 (diag/act)"
        }
    }
}

public enum AeroClickRoute: Sendable, Equatable {
    case panel
    case listen
    case diagnostic(DiagnosticSection, query: String?, dryRun: Bool)

    var logCategory: String {
        switch self {
        case .panel: "panel"
        case .listen: "listen"
        case let .diagnostic(section, _, _): "diag/\(section.rawValue)"
        }
    }
}

public enum AeroClickURLParseError: Error, Sendable, Equatable {
    case unsupportedScheme(String)
    case unknownRoute(String)
    case missingDiagnosticSection
    case unknownDiagnosticSection(String)
}

/// Pure parser for `aeroclick://` URL routes:
/// - `aeroclick://panel`
/// - `aeroclick://listen`
/// - `aeroclick://diag/{env,mic,stt,act}` (optional `?q=...&dryRun=1`)
public enum AeroClickURLParser: Sendable {
    public static let scheme = "aeroclick"

    public static func parse(_ url: URL) -> Result<AeroClickRoute, AeroClickURLParseError> {
        let rawScheme = (url.scheme ?? "").lowercased()
        guard rawScheme == scheme else {
            return .failure(.unsupportedScheme(rawScheme))
        }

        let host = (url.host ?? "").lowercased()
        switch host {
        case "panel":
            return .success(.panel)
        case "listen":
            return .success(.listen)
        case "diag":
            let pathSegments = url.pathComponents
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() }
                .filter { !$0.isEmpty }
            guard let sectionRaw = pathSegments.first else {
                return .failure(.missingDiagnosticSection)
            }
            guard let section = DiagnosticSection(rawValue: sectionRaw) else {
                return .failure(.unknownDiagnosticSection(sectionRaw))
            }

            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let queryItems = components?.queryItems ?? []
            let rawQuery = queryItems.first(where: { $0.name == "q" })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedQuery = (rawQuery?.isEmpty == false) ? rawQuery : nil
            let dryRunRaw = queryItems.first(where: { $0.name == "dryRun" })?.value?.lowercased()
            let dryRun = (dryRunRaw == "1" || dryRunRaw == "true" || dryRunRaw == "yes")

            return .success(.diagnostic(section, query: normalizedQuery, dryRun: dryRun))
        default:
            return .failure(.unknownRoute(host))
        }
    }
}

/// Registers `NSAppleEventManager` for `kInternetEventClass` / `kAEGetURL` (`aeroclick://`).
/// Buffers routes received during cold launch until the app delegate attaches its handler.
@MainActor
public final class AppleEventURLRouter: NSObject {
    private static let logger = Logger(subsystem: "com.local.aeroclick", category: "URLRouter")

    private var isRegistered = false
    private var pendingRoutes: [AeroClickRoute] = []
    private var onRoute: (@MainActor (AeroClickRoute) -> Void)?
    public var allowExternalListenURL: Bool

    public init(allowExternalListenURL: Bool = false) {
        self.allowExternalListenURL = allowExternalListenURL
        super.init()
    }

    public func register() {
        guard !isRegistered else { return }
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
        isRegistered = true
        Self.logger.info("Registered NSAppleEventManager handler for aeroclick:// URLs")
    }

    public func unregister() {
        guard isRegistered else { return }
        NSAppleEventManager.shared().removeEventHandler(
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
        isRegistered = false
    }

    public func setRouteHandler(_ handler: @escaping @MainActor (AeroClickRoute) -> Void) {
        onRoute = handler
        if !pendingRoutes.isEmpty {
            let queued = pendingRoutes
            pendingRoutes.removeAll()
            for route in queued {
                _ = deliver(route: route, using: handler)
            }
        }
    }

    /// Parses and dispatches an external `aeroclick://` URL, enforcing the external `listen` security gate.
    /// Returns `true` if delivered (or queued during cold launch) and `false` if rejected or blocked.
    @discardableResult
    public func dispatch(url: URL) -> Bool {
        switch AeroClickURLParser.parse(url) {
        case let .success(route):
            return dispatch(route: route)
        case .failure:
            Self.logger.error("Rejected URL route")
            return false
        }
    }

    @discardableResult
    public func dispatch(route: AeroClickRoute, rawURL _: String? = nil) -> Bool {
        if let onRoute {
            let delivered = deliver(route: route, using: onRoute)
            if delivered {
                Self.logger.info("Routed \(route.logCategory, privacy: .public)")
            }
            return delivered
        } else {
            pendingRoutes.append(route)
            return true
        }
    }

    private func deliver(route: AeroClickRoute, using handler: @MainActor (AeroClickRoute) -> Void) -> Bool {
        if route == .listen, !allowExternalListenURL {
            AeroLogger.trigger.warning(
                "Blocked external URL trigger: listen (disabled by default)"
            )
            return false
        }
        handler(route)
        return true
    }

    @objc private func handleGetURLEvent(
        _ event: NSAppleEventDescriptor,
        withReplyEvent replyEvent: NSAppleEventDescriptor
    ) {
        guard let urlString = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: urlString)
        else {
            Self.logger.warning("Received kAEGetURL event without valid direct object URL")
            return
        }

        _ = dispatch(url: url)
    }
}
