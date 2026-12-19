import Foundation
import Testing
@testable import AeroClick

@Suite("P0 URL Routing and AppTranslocation")
struct P0RoutingAndEnvironmentTests {
    @Test("Parses panel and listen routes")
    func parsesPanelAndListenRoutes() throws {
        let panelURL = try #require(URL(string: "aeroclick://panel"))
        let listenURL = try #require(URL(string: "aeroclick://listen"))

        #expect(AeroClickURLParser.parse(panelURL) == .success(.panel))
        #expect(AeroClickURLParser.parse(listenURL) == .success(.listen))
    }

    @Test("Parses all diagnostic routes and query parameters")
    func parsesDiagnosticRoutes() throws {
        let envURL = try #require(URL(string: "aeroclick://diag/env"))
        let micURL = try #require(URL(string: "aeroclick://diag/mic"))
        let sttURL = try #require(URL(string: "aeroclick://diag/stt"))
        let actURL = try #require(URL(string: "aeroclick://diag/act?q=%E6%89%93%E5%BC%80%E5%BE%AE%E4%BF%A1&dryRun=1"))

        #expect(AeroClickURLParser.parse(envURL) == .success(.diagnostic(.env, query: nil, dryRun: false)))
        #expect(AeroClickURLParser.parse(micURL) == .success(.diagnostic(.mic, query: nil, dryRun: false)))
        #expect(AeroClickURLParser.parse(sttURL) == .success(.diagnostic(.stt, query: nil, dryRun: false)))
        #expect(AeroClickURLParser.parse(actURL) == .success(.diagnostic(.act, query: "打开微信", dryRun: true)))
    }

    @Test("Handles edge cases: uppercase scheme, trailing slashes, boolean dryRun variants")
    func handlesRoutingEdgeCases() throws {
        let upperURL = try #require(URL(string: "AEROCLICK://DIAG/ENV/"))
        let trueDryRunURL = try #require(URL(string: "aeroclick://diag/act?dryRun=true"))
        let falseDryRunURL = try #require(URL(string: "aeroclick://diag/act?dryRun=0&q=%20%20"))

        #expect(AeroClickURLParser.parse(upperURL) == .success(.diagnostic(.env, query: nil, dryRun: false)))
        #expect(AeroClickURLParser.parse(trueDryRunURL) == .success(.diagnostic(.act, query: nil, dryRun: true)))
        #expect(AeroClickURLParser.parse(falseDryRunURL) == .success(.diagnostic(.act, query: nil, dryRun: false)))
    }

    @Test("Rejects unsupported schemes, unknown routes, and invalid diagnostic sections")
    func rejectsInvalidURLs() throws {
        let httpsURL = try #require(URL(string: "https://panel"))
        let unknownHostURL = try #require(URL(string: "aeroclick://settings"))
        let missingDiagURL = try #require(URL(string: "aeroclick://diag/"))
        let unknownDiagURL = try #require(URL(string: "aeroclick://diag/camera"))

        #expect(AeroClickURLParser.parse(httpsURL) == .failure(.unsupportedScheme("https")))
        #expect(AeroClickURLParser.parse(unknownHostURL) == .failure(.unknownRoute("settings")))
        #expect(AeroClickURLParser.parse(missingDiagURL) == .failure(.missingDiagnosticSection))
        #expect(AeroClickURLParser.parse(unknownDiagURL) == .failure(.unknownDiagnosticSection("camera")))
    }

    @Test("Detects AppTranslocation path and returns APP_TRANSLOCATED error code")
    func detectsAppTranslocation() {
        let normalPath = "/Users/test/Applications/AeroClick.app"
        let translocatedPath = "/private/var/folders/ab/cdef/T/AppTranslocation/1234-5678/d/AeroClick.app"

        #expect(AppBundleEnvironment.isTranslocated(bundlePath: normalPath) == false)
        #expect(AppBundleEnvironment.validateBundlePath(normalPath) == nil)
        #expect(AppBundleEnvironment.isTranslocated(bundlePath: "") == false)

        #expect(AppBundleEnvironment.isTranslocated(bundlePath: translocatedPath) == true)
        #expect(AppBundleEnvironment.validateBundlePath(translocatedPath) == .appTranslocated)
        #expect(AeroErrorCode.appTranslocated.rawValue == "APP_TRANSLOCATED")
    }

    @Test("AppleEventURLRouter blocks aeroclick://listen by default while keeping panel and diag working, and allows listen only when explicitly enabled")
    @MainActor
    func urlRouterBlocksExternalListenByDefaultAndAllowsWhenEnabled() throws {
        let listenURL = try #require(URL(string: "aeroclick://listen"))
        let panelURL = try #require(URL(string: "aeroclick://panel"))
        let diagURL = try #require(URL(string: "aeroclick://diag/env"))

        // 1. Default config (allowExternalListenURL == false): listen blocked, panel & diag pass
        let defaultRouter = AppleEventURLRouter()
        var defaultRoutes: [AeroClickRoute] = []
        defaultRouter.setRouteHandler { route in
            defaultRoutes.append(route)
        }

        #expect(defaultRouter.allowExternalListenURL == false)
        #expect(defaultRouter.dispatch(url: listenURL) == false)
        #expect(defaultRouter.dispatch(url: panelURL) == true)
        #expect(defaultRouter.dispatch(url: diagURL) == true)
        #expect(defaultRoutes == [.panel, .diagnostic(.env, query: nil, dryRun: false)])

        // 2. Cold-launch queued listen route is also blocked when handler attaches with allowExternalListenURL == false
        let coldBlockedRouter = AppleEventURLRouter()
        _ = coldBlockedRouter.dispatch(url: listenURL)
        _ = coldBlockedRouter.dispatch(url: panelURL)
        var coldBlockedRoutes: [AeroClickRoute] = []
        coldBlockedRouter.setRouteHandler { route in
            coldBlockedRoutes.append(route)
        }
        #expect(coldBlockedRoutes == [.panel])

        // 3. Explicitly enabled (allowExternalListenURL == true): listen, panel, and diag all pass
        let enabledRouter = AppleEventURLRouter(allowExternalListenURL: true)
        var enabledRoutes: [AeroClickRoute] = []
        enabledRouter.setRouteHandler { route in
            enabledRoutes.append(route)
        }

        #expect(enabledRouter.dispatch(url: listenURL) == true)
        #expect(enabledRouter.dispatch(url: panelURL) == true)
        #expect(enabledRouter.dispatch(url: diagURL) == true)
        #expect(enabledRoutes == [.listen, .panel, .diagnostic(.env, query: nil, dryRun: false)])
    }
}
