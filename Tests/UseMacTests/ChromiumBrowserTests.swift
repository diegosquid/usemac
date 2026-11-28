import Foundation
import XCTest
@testable import UseMacEngine
import UseMacProtocol

/// Which Chromium browser a connected extension runs in (#18): the shared mapping in NativeBrowserSiteRules, the
/// profile status, and the hello and ready frames.
final class ChromiumBrowserTests: XCTestCase {
    private typealias Rules = NativeBrowserSiteRules

    // MARK: - Mapping

    func testReportedFamilyMapsToItsBrowserAndUnknownMeansGoogleChrome() {
        XCTAssertEqual(Rules.browser(reported: nil), Rules.googleChrome)
        XCTAssertEqual(Rules.browser(reported: "chrome"), Rules.googleChrome)
        XCTAssertEqual(Rules.browser(reported: "vivaldi"), Rules.googleChrome)
        XCTAssertEqual(Rules.browser(reported: ""), Rules.googleChrome)
        XCTAssertEqual(Rules.browser(reported: "brave").bundleId, "com.brave.Browser")
        XCTAssertEqual(Rules.browser(reported: " Brave ").appName, "Brave Browser")
        XCTAssertEqual(Rules.browser(reported: "edge").bundleId, "com.microsoft.edgemac")
        XCTAssertEqual(Rules.browser(reported: "edge").appName, "Microsoft Edge")
        XCTAssertEqual(Rules.browser(reported: "opera").bundleId, "com.operasoftware.Opera")

        XCTAssertEqual(Rules.googleChrome.bundleId, TargetRules.chromeBundleId)
        XCTAssertEqual(Rules.googleChrome.appName, "Google Chrome")
        XCTAssertEqual(Rules.googleChrome.extensionsPage, "chrome://extensions")
        XCTAssertEqual(Rules.browser(reported: "brave").extensionsPage, "brave://extensions")
        XCTAssertEqual(Rules.browser(reported: "edge").extensionsPage, "edge://extensions")
    }

    func testRunningAppsPickChromesChannelsAndArcOnlyWhenCertain() {
        let canary = "com.google.Chrome.canary"
        let arc = "company.thebrowser.Browser"
        XCTAssertEqual(Rules.browser(reported: "chrome", runningBundleIds: [canary]).appName, "Google Chrome Canary")
        XCTAssertEqual(Rules.browser(reported: "Chrome", runningBundleIds: [arc, "com.apple.Safari"]).appName, "Arc")
        // An older extension (no report) or an unknown family is Google Chrome, whatever runs.
        XCTAssertEqual(Rules.browser(reported: nil, runningBundleIds: [arc]), Rules.googleChrome)
        XCTAssertEqual(Rules.browser(reported: "vivaldi", runningBundleIds: [canary]), Rules.googleChrome)
        XCTAssertEqual(Rules.browser(reported: "chrome", runningBundleIds: ["com.google.chrome.beta"]).appName, "Google Chrome Beta")
        // Google Chrome itself running, or two candidates: Google Chrome.
        XCTAssertEqual(Rules.browser(reported: "chrome", runningBundleIds: [TargetRules.chromeBundleId, canary]), Rules.googleChrome)
        XCTAssertEqual(Rules.browser(reported: "chrome", runningBundleIds: [canary, arc]), Rules.googleChrome)
        XCTAssertEqual(Rules.browser(reported: "chrome", runningBundleIds: []), Rules.googleChrome)
        // The running apps only choose within the reported family.
        XCTAssertEqual(Rules.browser(reported: "brave", runningBundleIds: [canary]).bundleId, "com.brave.Browser")
        XCTAssertEqual(Rules.browser(reported: "edge", runningBundleIds: ["com.microsoft.edgemac.Beta"]).appName, "Microsoft Edge Beta")
        XCTAssertEqual(Rules.browser(reported: "brave", runningBundleIds: ["com.brave.Browser", "com.brave.Browser.nightly"]).bundleId, "com.brave.Browser")
    }

    func testEveryKnownBrowserIsChromiumAndListedOnce() {
        let ids = Rules.knownBrowsers.map { $0.bundleId.lowercased() }
        XCTAssertEqual(Set(ids).count, ids.count)
        for browser in Rules.knownBrowsers {
            XCTAssertTrue(Rules.isChromiumApp(bundleId: browser.bundleId, name: nil), browser.bundleId)
            XCTAssertTrue(Rules.isChromiumApp(bundleId: nil, name: browser.appName), browser.appName)
            XCTAssertEqual(Rules.browser(bundleId: browser.bundleId.uppercased()), browser)
            XCTAssertTrue(browser.extensionsPage.hasSuffix("://extensions"), browser.extensionsPage)
        }
        // The first browser of each family is its stable release.
        for (family, bundleId) in [("chrome", "com.google.Chrome"), ("brave", "com.brave.Browser"), ("edge", "com.microsoft.edgemac"), ("opera", "com.operasoftware.Opera")] {
            XCTAssertEqual(Rules.knownBrowsers.first { $0.family == family }?.bundleId, bundleId)
        }
        XCTAssertNil(Rules.browser(bundleId: "com.apple.Safari"))
        XCTAssertNil(Rules.browser(bundleId: nil))
        XCTAssertNil(Rules.browser(bundleId: "  "))
    }

    // MARK: - Lookups by profile

    private func profile(_ name: String, _ bundleId: String?) -> BrowserProfileStatus {
        BrowserProfileStatus(
            id: UUID().uuidString, profileName: name, extensionVersion: "0.11.0", tabCount: 1,
            browserName: bundleId.flatMap { Rules.browser(bundleId: $0)?.appName }, browserBundleId: bundleId
        )
    }

    func testNativeWindowLookupAsksTheProfileOfThatBrowserOnly() {
        let chrome = profile("Work", "com.google.Chrome")
        let brave = profile("Home", "com.brave.Browser")
        XCTAssertEqual(Rules.profileName(forAppBundleId: "com.brave.Browser", in: [chrome, brave]), "Home")
        XCTAssertEqual(Rules.profileName(forAppBundleId: "COM.GOOGLE.CHROME", in: [chrome, brave]), "Work")
        // No profile in that browser, two of them, an unknown bundle ID or a shared name: the bridge decides, as before.
        XCTAssertNil(Rules.profileName(forAppBundleId: "com.microsoft.edgemac", in: [chrome, brave]))
        XCTAssertNil(Rules.profileName(forAppBundleId: "com.google.Chrome", in: [chrome, profile("Other", "com.google.Chrome")]))
        XCTAssertNil(Rules.profileName(forAppBundleId: nil, in: [chrome]))
        XCTAssertNil(Rules.profileName(forAppBundleId: "com.brave.Browser", in: [profile("Chrome", "com.google.Chrome"), profile("chrome", "com.brave.Browser")]))
        XCTAssertNil(Rules.profileName(forAppBundleId: "com.brave.Browser", in: [profile("Work", nil)]))
    }

    // MARK: - Restricted pages per browser

    func testExtensionStoresAreRestrictedInTheirOwnBrowser() {
        let edgeStore = "https://microsoftedge.microsoft.com/addons/detail/example"
        let operaStore = "https://addons.opera.com/en/extensions/"
        let webStore = "https://chromewebstore.google.com/detail/example"
        for id in ["com.microsoft.edgemac", "com.microsoft.edgemac.Beta"] {
            XCTAssertTrue(Rules.isRestrictedBrowserURL(edgeStore, browserBundleId: id), id)
            XCTAssertFalse(Rules.isRestrictedBrowserURL(operaStore, browserBundleId: id), id)
        }
        for id in ["com.google.Chrome", "com.google.Chrome.canary", "com.brave.Browser", "company.thebrowser.Browser"] {
            XCTAssertFalse(Rules.isRestrictedBrowserURL(edgeStore, browserBundleId: id), id)
            XCTAssertFalse(Rules.isRestrictedBrowserURL(operaStore, browserBundleId: id), id)
        }
        XCTAssertTrue(Rules.isRestrictedBrowserURL(operaStore, browserBundleId: "com.operasoftware.OperaGX"))
        // The Chrome Web Store and internal pages count in every browser; without a known browser, every store does.
        for id in [nil, "com.google.Chrome", "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser", "com.example.unknown"] {
            XCTAssertTrue(Rules.isRestrictedBrowserURL(webStore, browserBundleId: id), id ?? "nil")
            XCTAssertTrue(Rules.isRestrictedBrowserURL("https://chrome.google.com/webstore/detail/x", browserBundleId: id), id ?? "nil")
            for url in ["chrome://extensions", "brave://wallet", "edge://settings", "arc://settings", "chrome-extension://abc/page.html"] {
                XCTAssertTrue(Rules.isRestrictedBrowserURL(url, browserBundleId: id), "\(id ?? "nil"): \(url)")
            }
            XCTAssertFalse(Rules.isRestrictedBrowserURL("https://example.com/", browserBundleId: id), id ?? "nil")
        }
        XCTAssertTrue(Rules.isRestrictedBrowserURL(edgeStore))
        XCTAssertTrue(Rules.isRestrictedBrowserURL(operaStore))
        XCTAssertTrue(Rules.isRestrictedBrowserURL(edgeStore, browserBundleId: "com.example.unknown"))
    }

    // MARK: - Status and hello

    func testProfileStatusDecodesWithAndWithoutTheBrowserFields() throws {
        let old = #"{"id":"s1","profileName":"Work","extensionVersion":"0.10.0","tabCount":2,"extensionSource":"app"}"#
        let decodedOld = try JSONDecoder().decode(BrowserProfileStatus.self, from: Data(old.utf8))
        XCTAssertEqual(decodedOld.profileName, "Work")
        XCTAssertNil(decodedOld.browserName)
        XCTAssertNil(decodedOld.browserBundleId)

        let new = #"{"id":"s2","profileName":"Home","extensionVersion":"0.11.0","tabCount":1,"browserName":"Brave Browser","browserBundleId":"com.brave.Browser"}"#
        let decodedNew = try JSONDecoder().decode(BrowserProfileStatus.self, from: Data(new.utf8))
        XCTAssertEqual(decodedNew.browserName, "Brave Browser")
        XCTAssertEqual(decodedNew.browserBundleId, "com.brave.Browser")
        XCTAssertEqual(try JSONDecoder().decode(BrowserProfileStatus.self, from: JSONEncoder().encode(decodedNew)), decodedNew)
    }

    private func makeBridge(_ keyDir: URL, running: Set<String>) -> ChromeExtensionBridge {
        let bridge = ChromeExtensionBridge(port: 0, pairingStore: BridgePairingStore(directory: keyDir), bundledExtension: nil)
        bridge.runningBundleIds = { running }
        bridge.start()
        return bridge
    }

    /// Pairs a mock extension whose hello carries `browser` (left out when nil) and returns its `ready` frame.
    private func pair(port: UInt16, key: BridgeKey, profileName: String, browser: Any?) async throws -> (URLSessionWebSocketTask, [String: Any]) {
        let ws = try openMockExtensionSocket(port: port)
        let clientNonce = BridgeAuth.randomNonceHex()
        var hello: [String: Any] = [
            "type": "hello", "protocol": 2, "extensionVersion": "0.11.0", "profileName": profileName,
            "clientNonce": clientNonce, "hasKey": true
        ]
        if let browser { hello["browser"] = browser }
        try await sendBridgeJSON(hello, on: ws)
        let challenge = try await receiveBridgeJSON(from: ws)
        let serverNonce = try XCTUnwrap(challenge["serverNonce"] as? String)
        try await sendBridgeJSON(["type": "auth", "clientProof": BridgeAuth.clientProof(key: key, clientNonce: clientNonce, serverNonce: serverNonce)], on: ws)
        let ready = try await receiveBridgeJSON(from: ws)
        XCTAssertEqual(ready["type"] as? String, "ready")
        return (ws, ready)
    }

    func testHelloWithoutBrowserMeansGoogleChromeAndWithBrowserNamesIt() async throws {
        let keyDir = makeTemporaryBridgeKeyDirectory()
        defer { try? FileManager.default.removeItem(at: keyDir) }
        let bridge = makeBridge(keyDir, running: [])
        defer { bridge.stop() }
        let port = await waitForListeningPort(of: bridge)
        let key = try XCTUnwrap(bridge.pairingKeyText().flatMap(BridgeKey.init(text:)))

        // An extension that predates the field.
        let (oldWs, oldReady) = try await pair(port: port, key: key, profileName: "Work", browser: nil)
        defer { oldWs.cancel(with: .goingAway, reason: nil) }
        XCTAssertEqual(oldReady["browserName"] as? String, "Google Chrome")
        XCTAssertEqual(oldReady["browserBundleId"] as? String, "com.google.Chrome")

        let (braveWs, braveReady) = try await pair(port: port, key: key, profileName: "Home", browser: "brave")
        defer { braveWs.cancel(with: .goingAway, reason: nil) }
        XCTAssertEqual(braveReady["browserName"] as? String, "Brave Browser")
        XCTAssertEqual(braveReady["browserBundleId"] as? String, "com.brave.Browser")

        // A malformed value costs nothing but the browser name.
        let (oddWs, _) = try await pair(port: port, key: key, profileName: "Odd", browser: 42)
        defer { oddWs.cancel(with: .goingAway, reason: nil) }

        let connected = await waitForBridgeCondition { bridge.connectedProfiles().count == 3 }
        XCTAssertTrue(connected)
        let byName = Dictionary(uniqueKeysWithValues: bridge.connectedProfiles().map { ($0.profileName, $0) })
        XCTAssertEqual(byName["Work"]?.browserBundleId, "com.google.Chrome")
        XCTAssertEqual(byName["Work"]?.browserName, "Google Chrome")
        XCTAssertEqual(byName["Home"]?.browserBundleId, "com.brave.Browser")
        XCTAssertEqual(byName["Home"]?.browserName, "Brave Browser")
        XCTAssertEqual(byName["Odd"]?.browserBundleId, "com.google.Chrome")

        XCTAssertEqual(bridge.browser(forProfile: "home").bundleId, "com.brave.Browser")
        XCTAssertEqual(bridge.browser(forProfile: "Work"), Rules.googleChrome)
        XCTAssertEqual(bridge.browser(forProfile: "Nobody"), Rules.googleChrome)
    }

    func testHelloFromChromeWhileOnlyCanaryRunsIsCanary() async throws {
        let keyDir = makeTemporaryBridgeKeyDirectory()
        defer { try? FileManager.default.removeItem(at: keyDir) }
        let bridge = makeBridge(keyDir, running: ["com.google.Chrome.canary", "com.apple.finder"])
        defer { bridge.stop() }
        let port = await waitForListeningPort(of: bridge)
        let key = try XCTUnwrap(bridge.pairingKeyText().flatMap(BridgeKey.init(text:)))

        let (ws, ready) = try await pair(port: port, key: key, profileName: "Canary", browser: "chrome")
        defer { ws.cancel(with: .goingAway, reason: nil) }
        XCTAssertEqual(ready["browserName"] as? String, "Google Chrome Canary")
        let connected = await waitForBridgeCondition { !bridge.connectedProfiles().isEmpty }
        XCTAssertTrue(connected)
        XCTAssertEqual(bridge.connectedProfiles().first?.browserBundleId, "com.google.Chrome.canary")
        // A single connected profile answers for any query, as browser commands do.
        XCTAssertEqual(bridge.browser(forProfile: nil).appName, "Google Chrome Canary")
    }
}
