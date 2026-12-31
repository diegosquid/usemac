import CoreGraphics
import Foundation
import XCTest
@testable import UseMacEngine
@testable import UseMacProtocol

final class BrowserPerfOptimizationsTests: XCTestCase {
    private var savedRules: TargetRules = .defaults

    override func setUp() {
        super.setUp()
        savedRules = TargetRulesStore.shared.rules
    }

    override func tearDown() {
        TargetRulesStore.shared.update(savedRules, persist: false)
        super.tearDown()
    }

    private final class RecordedMessages: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [[String: Any]] = []
        func append(_ item: [String: Any]) { lock.lock(); list.append(item); lock.unlock() }
        func reset() { lock.lock(); list.removeAll(); lock.unlock() }
        var all: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return list }
        var commands: [String] { all.filter { ($0["type"] as? String) == "request" }.compactMap { $0["command"] as? String } }
    }

    private func renderTestJPEG(
        width: Int = 320,
        height: Int = 200,
        fill: (CGFloat, CGFloat, CGFloat) = (1, 1, 1),
        rect: (x: Int, y: Int, w: Int, h: Int, r: CGFloat, g: CGFloat, b: CGFloat)? = nil
    ) throws -> Data {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw XCTSkip("Unable to create CGContext")
        }
        ctx.setFillColor(red: fill.0, green: fill.1, blue: fill.2, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if let r = rect {
            ctx.setFillColor(red: r.r, green: r.g, blue: r.b, alpha: 1)
            ctx.fill(CGRect(x: r.x, y: r.y, width: r.w, height: r.h))
        }
        let img = try XCTUnwrap(ctx.makeImage())
        return try XCTUnwrap(LocalVisionEngine.encodeJPEG(img, quality: 0.85))
    }

    // MARK: - 1. 1-Turn browser_open with `site_rules` Sync & Redirect Governance

    func testOneTurnBrowserOpenWithSiteRulesSyncAndPushUpdates() async throws {
        TargetRulesStore.shared.update(
            TargetRules(deniedSites: ["vault.example"], askSites: ["ask.example"], readOnlySites: ["readonly.example"]),
            persist: false
        )
        let keyDir = makeTemporaryBridgeKeyDirectory()
        defer { try? FileManager.default.removeItem(at: keyDir) }

        let service = UseMacEngineService(
            socketPath: "/tmp/usemac-perf-open-\(UUID().uuidString.prefix(8)).sock",
            extensionPort: 0,
            bridgeKeyDirectory: keyDir
        )
        service.chromeBridge.baseCommandTimeoutSeconds = 3
        service.chromeBridge.start()
        defer { service.chromeBridge.stop() }

        let port = await waitForListeningPort(of: service.chromeBridge)
        let key = try XCTUnwrap(service.bridgePairingKeyText().flatMap(BridgeKey.init(text:)))

        // Handshake manually so we can inspect the `ready` frame for `siteRules`.
        let wsTask = try openMockExtensionSocket(port: port)
        defer { wsTask.cancel(with: .goingAway, reason: nil) }
        let nonce = BridgeAuth.randomNonceHex()
        try await sendBridgeJSON([
            "type": "hello",
            "protocol": 2,
            "extensionVersion": "1.6.0",
            "profileName": "SiteRulesProf",
            "clientNonce": nonce,
            "hasKey": true,
            "capabilities": ["site_rules", "cdp_ax", "emulation"]
        ], on: wsTask)
        let challenge = try await receiveBridgeJSON(from: wsTask)
        let serverNonce = try XCTUnwrap(challenge["serverNonce"] as? String)
        try await sendBridgeJSON([
            "type": "auth",
            "clientProof": BridgeAuth.clientProof(key: key, clientNonce: nonce, serverNonce: serverNonce)
        ], on: wsTask)
        let ready = try await receiveBridgeJSON(from: wsTask)
        XCTAssertEqual(ready["type"] as? String, "ready")
        let readyRules = try XCTUnwrap(ready["siteRules"] as? [String: Any])
        XCTAssertEqual(readyRules["deniedSites"] as? [String], ["vault.example"])
        XCTAssertEqual(readyRules["askSites"] as? [String], ["ask.example"])
        XCTAssertEqual(readyRules["readOnlySites"] as? [String], ["readonly.example"])

        XCTAssertTrue(service.chromeBridge.supportsSiteRules(forProfileQuery: "SiteRulesProf"))
        XCTAssertTrue(service.chromeBridge.supportsCDPAX(forProfileQuery: "SiteRulesProf"))

        let recorded = RecordedMessages()
        let responder = Task {
            while !Task.isCancelled {
                guard let obj = try? await receiveBridgeJSON(from: wsTask) else { break }
                recorded.append(obj)
                guard (obj["type"] as? String) == "request",
                      let id = obj["id"] as? String,
                      let command = obj["command"] as? String else { continue }
                if command == "open" {
                    let url = obj["url"] as? String ?? ""
                    if url.contains("redir-readonly") {
                        try? await sendBridgeJSON([
                            "type": "response",
                            "id": id,
                            "ok": true,
                            "tabId": 52,
                            "profileName": "SiteRulesProf",
                            "url": "https://readonly.example/page",
                            "title": "ReadOnly",
                            "deferredMutationsForRule": "readOnly"
                        ], on: wsTask)
                    } else if url.contains("redir-ask") {
                        try? await sendBridgeJSON([
                            "type": "response",
                            "id": id,
                            "ok": true,
                            "tabId": 53,
                            "profileName": "SiteRulesProf",
                            "url": "https://ask.example/confirm",
                            "title": "Ask",
                            "deferredMutationsForRule": "ask"
                        ], on: wsTask)
                    } else {
                        try? await sendBridgeJSON([
                            "type": "response",
                            "id": id,
                            "ok": true,
                            "tabId": 51,
                            "profileName": "SiteRulesProf",
                            "url": url,
                            "title": "Allowed Page",
                            "actionResult": [
                                "success": true,
                                "totalLatencyMs": 2.0,
                                "stepResults": [
                                    ["index": 0, "action": "click", "success": true, "mechanism": "cdp", "latencyMs": 1.0]
                                ]
                            ]
                        ], on: wsTask)
                    }
                } else if command == "tabs" {
                    try? await sendBridgeJSON([
                        "type": "response",
                        "id": id,
                        "ok": true,
                        "profileName": "SiteRulesProf",
                        "tabs": [
                            ["tabId": 53, "title": "Ask", "url": "https://ask.example/confirm", "active": true, "usemac": true]
                        ]
                    ], on: wsTask)
                } else if command == "act" {
                    try? await sendBridgeJSON([
                        "type": "response",
                        "id": id,
                        "ok": true,
                        "tabId": obj["tabId"] as? Int ?? 53,
                        "profileName": "SiteRulesProf",
                        "url": "https://ask.example/confirm",
                        "actionResult": [
                            "success": true,
                            "totalLatencyMs": 1.5,
                            "stepResults": [["index": 0, "action": "click", "success": true, "mechanism": "cdp", "latencyMs": 1.0]]
                        ]
                    ], on: wsTask)
                }
            }
        }
        defer { responder.cancel() }

        // A. Live TargetRules update pushes `{"type":"site_rules","siteRules":{...}}` to ready session!
        TargetRulesStore.shared.update(
            TargetRules(deniedSites: ["vault.example", "bank.example"], askSites: ["ask.example"], readOnlySites: ["readonly.example"]),
            persist: false
        )
        let pushedRules = await waitForBridgeCondition {
            recorded.all.contains { ($0["type"] as? String) == "site_rules" }
        }
        XCTAssertTrue(pushedRules, "TargetRules update must push site_rules to site_rules-capable sessions")

        // B. 1-Turn browser_open sends inline steps + autoDismissOverlays in ONE `open` command (no follow-up `act`)!
        recorded.reset()
        let oneTurn = await service.handle(RPCRequest(
            method: .browserOpen,
            browserOpen: BrowserOpenParams(
                url: "https://fine.example/app",
                profile: "SiteRulesProf",
                steps: [ActionStep(action: .click, elementId: "@b1")],
                autoDismissOverlays: true
            )
        ))
        XCTAssertTrue(oneTurn.ok, String(describing: oneTurn.error))
        XCTAssertEqual(recorded.commands, ["open"], "Expected true 1-turn open with zero follow-up act")
        let openCmd = try XCTUnwrap(recorded.all.first { ($0["command"] as? String) == "open" })
        XCTAssertNotNil(openCmd["steps"], "Inline steps must stay inline on site_rules-capable extension")
        XCTAssertEqual(openCmd["autoDismissOverlays"] as? Bool, true)

        // C. Redirect hitting readOnly returns deferredMutationsForRule="readOnly" -> daemon refuses with POLICY_BLOCKED!
        recorded.reset()
        let roRedir = await service.handle(RPCRequest(
            method: .browserOpen,
            browserOpen: BrowserOpenParams(
                url: "https://short.example/redir-readonly",
                profile: "SiteRulesProf",
                steps: [ActionStep(action: .click, elementId: "@b1")]
            )
        ))
        XCTAssertEqual(roRedir.error?.code, "POLICY_BLOCKED")
        XCTAssertEqual(recorded.commands, ["open"])

        // D. Redirect hitting ask returns deferredMutationsForRule="ask" -> daemon prompts user, then runs follow-up act!
        recorded.reset()
        service.approvals.timeoutInterval = 3
        let pendingAsk = Task {
            await service.handle(RPCRequest(
                method: .browserOpen,
                browserOpen: BrowserOpenParams(
                    url: "https://short.example/redir-ask",
                    profile: "SiteRulesProf",
                    steps: [ActionStep(action: .click, elementId: "@b1")]
                )
            ))
        }
        let promptShown = await waitForBridgeCondition { service.approvals.currentPrompt != nil }
        XCTAssertTrue(promptShown)
        let prompt = try XCTUnwrap(service.approvals.currentPrompt)
        XCTAssertTrue(service.approvals.decide(
            promptId: prompt.id,
            decision: .allowOnce,
            click: .init(sourcePid: 0, downTime: 1, upTime: 1.1)
        ))
        let askResult = await pendingAsk.value
        XCTAssertTrue(askResult.ok, String(describing: askResult.error))
        XCTAssertEqual(recorded.commands.filter { $0 == "open" || $0 == "act" }, ["open", "act"])
    }

    func testLegacyExtensionWithoutSiteRulesSkipsFirstOpenObservationWhenDeferringSteps() async throws {
        TargetRulesStore.shared.update(TargetRules(deniedSites: ["vault.example"]), persist: false)
        let keyDir = makeTemporaryBridgeKeyDirectory()
        defer { try? FileManager.default.removeItem(at: keyDir) }

        let service = UseMacEngineService(
            socketPath: "/tmp/usemac-perf-legacy-\(UUID().uuidString.prefix(8)).sock",
            extensionPort: 0,
            bridgeKeyDirectory: keyDir
        )
        service.chromeBridge.baseCommandTimeoutSeconds = 3
        service.chromeBridge.start()
        defer { service.chromeBridge.stop() }

        let port = await waitForListeningPort(of: service.chromeBridge)
        let key = try XCTUnwrap(service.bridgePairingKeyText().flatMap(BridgeKey.init(text:)))
        let wsTask = try await connectAuthenticatedMockExtension(port: port, key: key, profileName: "LegacyProf", capabilities: [])
        defer { wsTask.cancel(with: .goingAway, reason: nil) }
        let ready = await waitForBridgeCondition { service.chromeBridge.connectedProfiles().first?.profileName == "LegacyProf" }
        XCTAssertTrue(ready)

        let recorded = RecordedMessages()
        let responder = Task {
            while !Task.isCancelled {
                guard let obj = try? await receiveBridgeJSON(from: wsTask) else { break }
                recorded.append(obj)
                guard (obj["type"] as? String) == "request",
                      let id = obj["id"] as? String,
                      let command = obj["command"] as? String else { continue }
                if command == "tabs" {
                    try? await sendBridgeJSON([
                        "type": "response", "id": id, "ok": true, "profileName": "LegacyProf",
                        "tabs": [["tabId": 88, "title": "Fine", "url": "https://fine.example/", "active": true, "usemac": true]]
                    ], on: wsTask)
                } else {
                    try? await sendBridgeJSON([
                        "type": "response", "id": id, "ok": true, "tabId": 88, "profileName": "LegacyProf", "url": "https://fine.example/",
                        "actionResult": ["success": true, "totalLatencyMs": 1.0, "stepResults": [["index": 0, "action": "click", "success": true, "mechanism": "cdp", "latencyMs": 1.0]]]
                    ], on: wsTask)
                }
            }
        }
        defer { responder.cancel() }

        let resp = await service.handle(RPCRequest(
            method: .browserOpen,
            browserOpen: BrowserOpenParams(
                url: "https://fine.example/",
                profile: "LegacyProf",
                steps: [ActionStep(action: .click, elementId: "@b1")]
            )
        ))
        XCTAssertTrue(resp.ok, String(describing: resp.error))
        let openCmd = try XCTUnwrap(recorded.all.first { ($0["command"] as? String) == "open" })
        XCTAssertNil(openCmd["steps"], "Legacy extension without site_rules must still defer steps")
        XCTAssertEqual(openCmd["observationMode"] as? String, "none", "First open leg must skip full observation when follow-up act will run immediately")
    }

    // MARK: - 2. tabs_snapshot Warm Cache, Untargeted tabId==nil Hit & No Double lookupRulesTab

    func testTabsSnapshotWarmsCacheForUntargetedCallsAndThreadedDecisionPreventsDoubleLookup() async throws {
        TargetRulesStore.shared.update(
            TargetRules(deniedSites: ["blocked.example"], askSites: ["ask.example"]),
            persist: false
        )
        let keyDir = makeTemporaryBridgeKeyDirectory()
        defer { try? FileManager.default.removeItem(at: keyDir) }

        let service = UseMacEngineService(
            socketPath: "/tmp/usemac-perf-tabs-\(UUID().uuidString.prefix(8)).sock",
            extensionPort: 0,
            bridgeKeyDirectory: keyDir
        )
        service.chromeBridge.baseCommandTimeoutSeconds = 3
        service.chromeBridge.start()
        defer { service.chromeBridge.stop() }

        let port = await waitForListeningPort(of: service.chromeBridge)
        let key = try XCTUnwrap(service.bridgePairingKeyText().flatMap(BridgeKey.init(text:)))
        let wsTask = try await connectAuthenticatedMockExtension(port: port, key: key, profileName: "WarmCacheProf")
        defer { wsTask.cancel(with: .goingAway, reason: nil) }
        let ready = await waitForBridgeCondition { service.chromeBridge.connectedProfiles().first?.profileName == "WarmCacheProf" }
        XCTAssertTrue(ready)

        let recorded = RecordedMessages()
        let responder = Task {
            while !Task.isCancelled {
                guard let obj = try? await receiveBridgeJSON(from: wsTask) else { break }
                recorded.append(obj)
                guard (obj["type"] as? String) == "request",
                      let id = obj["id"] as? String,
                      let command = obj["command"] as? String else { continue }
                if command == "tabs" {
                    try? await sendBridgeJSON([
                        "type": "response", "id": id, "ok": true, "profileName": "WarmCacheProf", "tabId": 10,
                        "tabs": [["tabId": 10, "title": "Fine", "url": "https://fine.example/", "active": true, "usemac": true]]
                    ], on: wsTask)
                } else if command == "act" {
                    try? await sendBridgeJSON([
                        "type": "response", "id": id, "ok": true, "tabId": 10, "profileName": "WarmCacheProf", "url": "https://fine.example/",
                        "actionResult": ["success": true, "totalLatencyMs": 1.0, "stepResults": [["index": 0, "action": "click", "success": true, "mechanism": "cdp", "latencyMs": 1.0]]]
                    ], on: wsTask)
                } else {
                    try? await sendBridgeJSON([
                        "type": "response", "id": id, "ok": true, "tabId": 10, "profileName": "WarmCacheProf", "url": "https://fine.example/",
                        "snapshot": [
                            "app": ["pid": 0, "name": "Chrome (WarmCacheProf)", "isActive": false, "isHidden": false],
                            "timestampMs": 1000, "latencyMs": 1.0, "fromHotCache": false, "elements": []
                        ]
                    ], on: wsTask)
                }
            }
        }
        defer { responder.cancel() }

        // A. Even BEFORE tabs_snapshot (cold cache, askSites active), handleBrowserAct must NOT run `tabs` twice!
        recorded.reset()
        let coldAct = await service.handle(RPCRequest(
            method: .browserAct,
            browserAct: BrowserActParams(
                profile: "WarmCacheProf",
                tabId: 10,
                steps: [ActionStep(action: .click, elementId: "@b1")],
                returnObservation: false
            )
        ))
        XCTAssertTrue(coldAct.ok, String(describing: coldAct.error))
        XCTAssertEqual(recorded.commands, ["tabs", "act"], "Threaded GovernedSiteDecision must prevent a 2nd `tabs` lookup")

        // B. Send `tabs_snapshot` -> untargeted (`tabId: nil`) observe AND act incur ZERO `tabs` lookups!
        try await sendBridgeJSON([
            "type": "tabs_snapshot",
            "tabs": [
                ["tabId": 10, "url": "https://fine.example/home", "loading": false, "active": true],
                ["tabId": 20, "url": "https://blocked.example/vault", "loading": false, "active": false]
            ]
        ], on: wsTask)
        let warmed = await waitForBridgeCondition {
            service.chromeBridge.liveLastActiveTabId(profileQuery: "WarmCacheProf") == 10
        }
        XCTAssertTrue(warmed)

        recorded.reset()
        let untargetedObs = await service.chromeBridge.observe(BrowserObserveParams(profile: "WarmCacheProf", tabId: nil))
        XCTAssertTrue(untargetedObs.ok)
        XCTAssertEqual(recorded.commands, ["observe"], "Untargeted observe must hit tabs_snapshot + lastActiveTabId cache with zero tabs lookup")

        recorded.reset()
        let untargetedAct = await service.handle(RPCRequest(
            method: .browserAct,
            browserAct: BrowserActParams(
                profile: "WarmCacheProf",
                tabId: nil,
                steps: [ActionStep(action: .click, elementId: "@b1")],
                returnObservation: false
            )
        ))
        XCTAssertTrue(untargetedAct.ok)
        XCTAssertEqual(recorded.commands, ["act"], "Untargeted browser_act must hit warm cache with zero tabs lookup")
    }

    // MARK: - 3. domUnchanged No-OCR Fix, returnImageContent Stripping, Accurate Latency, Crop Dimensions

    func testIsDOMUnchangedReturnsFalseWithoutObservationOrDiff() {
        let emptyDiffSnap = WindowSnapshot(
            app: AppDescriptor(pid: 0, name: "Chrome"),
            timestampMs: 1,
            latencyMs: 1,
            elements: [],
            diff: SnapshotDiff(added: [], removedIds: [], changed: [], summary: "0 changed")
        )
        let noDiffSnap = WindowSnapshot(
            app: AppDescriptor(pid: 0, name: "Chrome"),
            timestampMs: 1,
            latencyMs: 1,
            elements: [],
            diff: nil
        )
        let step = ActionStep(action: .click, elementId: "@b1")

        let noObsResult = BatchActionResult(success: true, totalLatencyMs: 1, stepResults: [], observation: nil)
        XCTAssertFalse(UseMacEngineService.isDOMUnchanged(
            actionResult: noObsResult,
            params: BrowserActParams(steps: [step], returnObservation: true)
        ))

        let withEmptyDiff = BatchActionResult(success: true, totalLatencyMs: 1, stepResults: [], observation: emptyDiffSnap)
        XCTAssertFalse(UseMacEngineService.isDOMUnchanged(
            actionResult: withEmptyDiff,
            params: BrowserActParams(steps: [step], returnObservation: false)
        ))
        XCTAssertFalse(UseMacEngineService.isDOMUnchanged(
            actionResult: withEmptyDiff,
            params: BrowserActParams(steps: [step], returnObservation: true, observationMode: ObservationMode.none)
        ))
        XCTAssertTrue(UseMacEngineService.isDOMUnchanged(
            actionResult: withEmptyDiff,
            params: BrowserActParams(steps: [step], returnObservation: true, observationMode: .auto)
        ))

        let withNilDiff = BatchActionResult(success: true, totalLatencyMs: 1, stepResults: [], observation: noDiffSnap)
        XCTAssertFalse(UseMacEngineService.isDOMUnchanged(
            actionResult: withNilDiff,
            params: BrowserActParams(steps: [step], returnObservation: true, observationMode: .auto)
        ))
    }

    func testBrowserActSkipsHiddenOCRAndStripsBase64WhenReturnImageContentIsFalse() async throws {
        TargetRulesStore.shared.update(TargetRules(), persist: false)
        let keyDir = makeTemporaryBridgeKeyDirectory()
        defer { try? FileManager.default.removeItem(at: keyDir) }

        let service = UseMacEngineService(
            socketPath: "/tmp/usemac-perf-ocr-\(UUID().uuidString.prefix(8)).sock",
            extensionPort: 0,
            bridgeKeyDirectory: keyDir
        )
        service.chromeBridge.baseCommandTimeoutSeconds = 3
        service.chromeBridge.start()
        defer { service.chromeBridge.stop() }

        let port = await waitForListeningPort(of: service.chromeBridge)
        let key = try XCTUnwrap(service.bridgePairingKeyText().flatMap(BridgeKey.init(text:)))
        let wsTask = try await connectAuthenticatedMockExtension(port: port, key: key, profileName: "NoOCRProf")
        defer { wsTask.cancel(with: .goingAway, reason: nil) }
        let ready = await waitForBridgeCondition { service.chromeBridge.connectedProfiles().first?.profileName == "NoOCRProf" }
        XCTAssertTrue(ready)

        let beforeJPEG = try renderTestJPEG(width: 640, height: 400)
        let afterJPEG = try renderTestJPEG(width: 640, height: 400, rect: (x: 40, y: 40, w: 120, h: 80, r: 0.1, g: 0.2, b: 0.8))

        let responder = Task {
            while !Task.isCancelled {
                guard let obj = try? await receiveBridgeJSON(from: wsTask) else { break }
                guard (obj["type"] as? String) == "request",
                      let id = obj["id"] as? String,
                      let command = obj["command"] as? String else { continue }
                switch command {
                case "screenshot":
                    try? await sendBridgeJSON([
                        "type": "response",
                        "id": id,
                        "ok": true,
                        "tabId": 10,
                        "profileName": "NoOCRProf",
                        "url": "https://fine.example/",
                        "screenshotBase64": afterJPEG.base64EncodedString(),
                        "screenshotWidth": 640,
                        "screenshotHeight": 400
                    ], on: wsTask)
                case "observe":
                    try? await sendBridgeJSON([
                        "type": "response",
                        "id": id,
                        "ok": true,
                        "tabId": 10,
                        "profileName": "NoOCRProf",
                        "url": "https://fine.example/",
                        "screenshotBase64": afterJPEG.base64EncodedString(),
                        "screenshotWidth": 640,
                        "screenshotHeight": 400,
                        "snapshot": [
                            "app": ["pid": 0, "name": "Chrome (NoOCRProf)", "isActive": false, "isHidden": false],
                            "timestampMs": 1000, "latencyMs": 1.0, "fromHotCache": false, "elements": [],
                            "axNodes": [
                                ["nodeId": "1", "backendNodeId": 101, "role": "RootWebArea", "name": "Fine", "childIds": ["2"]],
                                ["nodeId": "2", "backendNodeId": 102, "role": "button", "name": "Go"]
                            ]
                        ]
                    ], on: wsTask)
                case "act":
                    try? await sendBridgeJSON([
                        "type": "response",
                        "id": id,
                        "ok": true,
                        "tabId": 10,
                        "profileName": "NoOCRProf",
                        "url": "https://fine.example/",
                        "screenshotBase64": afterJPEG.base64EncodedString(),
                        "screenshotWidth": 640,
                        "screenshotHeight": 400,
                        "actionResult": [
                            "success": true,
                            "totalLatencyMs": 1.0,
                            "stepResults": [
                                ["index": 0, "action": "click", "success": true, "mechanism": "cdp", "latencyMs": 1.0]
                            ]
                        ]
                    ], on: wsTask)
                default:
                    try? await sendBridgeJSON(["type": "response", "id": id, "ok": true, "profileName": "NoOCRProf"], on: wsTask)
                }
            }
        }
        defer { responder.cancel() }

        // Seed a before-frame via off-queue preview frame pipeline
        try await sendBridgeJSON([
            "type": "frame",
            "tabId": 10,
            "profileName": "NoOCRProf",
            "url": "https://fine.example/",
            "title": "Fine",
            "viewportWidth": 640,
            "viewportHeight": 400,
            "jpegBase64": beforeJPEG.base64EncodedString()
        ], on: wsTask)
        let cachedBefore = await waitForBridgeCondition {
            service.chromeBridge.latestFrame(profileQuery: "NoOCRProf", tabId: 10) != nil
        }
        XCTAssertTrue(cachedBefore)

        // 1. browser_act with returnObservation: false MUST NOT run computeDirtyRegion or hidden OCR, and strips base64Data!
        let fastAct = await service.handle(RPCRequest(
            method: .browserAct,
            browserAct: BrowserActParams(
                profile: "NoOCRProf",
                tabId: 10,
                steps: [ActionStep(action: .click, elementId: "@b1")],
                returnObservation: false,
                returnImageContent: false
            )
        ))
        XCTAssertTrue(fastAct.ok)
        XCTAssertNil(fastAct.actionResult?.dirtyRect, "Must skip computeDirtyRegion when diffCrop/verify/scroll-stall are not active")
        XCTAssertNil(fastAct.actionResult?.visualDeltaOCR, "Must never run hidden OCR when returnObservation == false")
        XCTAssertNil(fastAct.screenshot?.base64Data, "Must strip base64Data when returnImageContent == false")
        XCTAssertGreaterThan(fastAct.serverLatencyMs, 0)

        // 2. browser_screenshot(returnImageContent: false) strips base64Data while preserving path & byteCount;
        //    browser_screenshot(returnImageContent: true) retains base64Data.
        let shotNoB64 = await service.handle(RPCRequest(
            method: .browserScreenshot,
            browserScreenshot: BrowserScreenshotParams(profile: "NoOCRProf", tabId: 10, returnImageContent: false)
        ))
        XCTAssertTrue(shotNoB64.ok)
        XCTAssertNil(shotNoB64.screenshot?.base64Data)
        XCTAssertGreaterThan(shotNoB64.screenshot?.byteCount ?? 0, 0)

        let shotWithB64 = await service.handle(RPCRequest(
            method: .browserScreenshot,
            browserScreenshot: BrowserScreenshotParams(profile: "NoOCRProf", tabId: 10, returnImageContent: true)
        ))
        XCTAssertTrue(shotWithB64.ok)
        XCTAssertNotNil(shotWithB64.screenshot?.base64Data)

        // 3. browser_observe(includeScreenshot: true, returnImageContent: false) strips base64Data & bridge populates axCompacted!
        let obsNoB64 = await service.handle(RPCRequest(
            method: .browserObserve,
            browserObserve: BrowserObserveParams(profile: "NoOCRProf", tabId: 10, includeScreenshot: true, returnImageContent: false)
        ))
        XCTAssertTrue(obsNoB64.ok)
        XCTAssertNil(obsNoB64.screenshot?.base64Data)

        let bridgeObs = await service.chromeBridge.observe(BrowserObserveParams(profile: "NoOCRProf", tabId: 10))
        XCTAssertTrue(bridgeObs.ok)
        XCTAssertNotNil(bridgeObs.screenshotData, "BridgeResponse must carry raw decoded screenshotData")
        XCTAssertTrue(bridgeObs.axCompacted?.outline.contains("btn Go") == true)

        // 4. cropJPEGWithDimensions returns valid cropped JPEG and exact dimensions without re-decoding.
        let cropped = try XCTUnwrap(UseMacEngineService.cropJPEGWithDimensions(
            fromJPEG: afterJPEG,
            rect: ScreenRect(x: 40, y: 40, width: 120, height: 80),
            padding: 10,
            maxDimension: 1024,
            quality: 0.8
        ))
        XCTAssertEqual(cropped.width, 140)
        XCTAssertEqual(cropped.height, 100)
        XCTAssertGreaterThan(cropped.data.count, 0)

        // 5. vision_query with fresh cached browser frame resolves in-memory without writing a temp file!
        let visionResp = await service.handle(RPCRequest(
            method: .visionQuery,
            visionQuery: VisionQueryParams(mode: "ocr", profile: "NoOCRProf", tabId: 10)
        ))
        XCTAssertTrue(visionResp.ok, String(describing: visionResp.error))
        XCTAssertNil(visionResp.visionResult?.imagePath, "In-memory cached frame vision_query must not write a temp file")
    }
}
