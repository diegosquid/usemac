import CoreGraphics
import Foundation
import os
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

        // B. Send `tabs_snapshot` with UseMac ownership -> untargeted (`tabId: nil`) observe AND act incur ZERO `tabs` lookups!
        try await sendBridgeJSON([
            "type": "tabs_snapshot",
            "lastTabId": 10,
            "tabs": [
                ["tabId": 10, "url": "https://fine.example/home", "loading": false, "active": true, "usemac": true],
                ["tabId": 20, "url": "https://blocked.example/vault", "loading": false, "active": false, "usemac": false]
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

    // MARK: - 4. Bug #1 Regression: Compound Extract Step Filtering & Sanitization

    func testCompoundExtractStepsFilterNetworkAndConsoleAndRebuildMessage() async throws {
        TargetRulesStore.shared.update(TargetRules(deniedSites: ["blocked.example"]), persist: false)
        let keyDir = makeTemporaryBridgeKeyDirectory()
        defer { try? FileManager.default.removeItem(at: keyDir) }

        let service = UseMacEngineService(
            socketPath: "/tmp/usemac-bug1-\(UUID().uuidString.prefix(8)).sock",
            extensionPort: 0,
            bridgeKeyDirectory: keyDir
        )
        service.chromeBridge.baseCommandTimeoutSeconds = 3
        service.chromeBridge.start()
        defer { service.chromeBridge.stop() }

        let port = await waitForListeningPort(of: service.chromeBridge)
        let key = try XCTUnwrap(service.bridgePairingKeyText().flatMap(BridgeKey.init(text:)))
        let wsTask = try await connectAuthenticatedMockExtension(port: port, key: key, profileName: "ExtractSecProf")
        defer { wsTask.cancel(with: .goingAway, reason: nil) }
        let ready = await waitForBridgeCondition { service.chromeBridge.connectedProfiles().first?.profileName == "ExtractSecProf" }
        XCTAssertTrue(ready)

        let rawNetworkJSON = #"[{"url":"https://allowed.example/api","status":200},{"url":"https://blocked.example/secret","status":200}]"#
        let rawConsoleJSON = #"{"entries":[{"seq":1,"level":"log","source":"console-api","text":"ok Bearer sk-live-secret9876543210","timestampMs":1000,"frameOrigin":"https://allowed.example","url":"https://allowed.example/app.js"},{"seq":2,"level":"error","source":"console-api","text":"secret-iframe-leak","timestampMs":1001,"frameOrigin":"https://blocked.example","url":"https://blocked.example/frame.js"},{"seq":3,"level":"warn","source":"console-api","text":"no-origin-leak","timestampMs":1002,"url":"https://allowed.example/app.js"}],"droppedCount":0,"repeatedCount":0}"#

        let responder = Task {
            while !Task.isCancelled {
                guard let obj = try? await receiveBridgeJSON(from: wsTask) else { break }
                guard (obj["type"] as? String) == "request",
                      let id = obj["id"] as? String,
                      let command = obj["command"] as? String else { continue }
                if command == "tabs" {
                    try? await sendBridgeJSON([
                        "type": "response", "id": id, "ok": true, "profileName": "ExtractSecProf",
                        "tabs": [["tabId": 77, "title": "App", "url": "https://allowed.example/app", "active": true, "usemac": true]]
                    ], on: wsTask)
                } else if command == "act" {
                    try? await sendBridgeJSON([
                        "type": "response", "id": id, "ok": true, "tabId": 77,
                        "profileName": "ExtractSecProf", "url": "https://allowed.example/app",
                        "actionResult": [
                            "success": true,
                            "totalLatencyMs": 2.0,
                            "stepResults": [
                                [
                                    "index": 0, "action": "extract", "success": true, "mechanism": "cdp-extract (network)", "latencyMs": 1.0,
                                    "message": rawNetworkJSON,
                                    "extractResult": [
                                        "mode": "network", "tabId": 77, "url": "https://allowed.example/app",
                                        "latencyMs": 1.0, "rowCount": 2, "jsonResult": rawNetworkJSON
                                    ]
                                ],
                                [
                                    "index": 1, "action": "extract", "success": true, "mechanism": "cdp-extract (console)", "latencyMs": 1.0,
                                    "message": rawConsoleJSON,
                                    "extractResult": [
                                        "mode": "console", "tabId": 77, "url": "https://allowed.example/app",
                                        "latencyMs": 1.0, "rowCount": 3, "jsonResult": rawConsoleJSON
                                    ]
                                ]
                            ]
                        ]
                    ], on: wsTask)
                }
            }
        }
        defer { responder.cancel() }

        let resp = await service.handle(RPCRequest(
            method: .browserAct,
            browserAct: BrowserActParams(
                profile: "ExtractSecProf",
                tabId: 77,
                steps: [
                    ActionStep(action: .extract, mode: "network"),
                    ActionStep(action: .extract, mode: "console")
                ],
                returnObservation: false
            )
        ))
        XCTAssertTrue(resp.ok, String(describing: resp.error))
        let steps = try XCTUnwrap(resp.actionResult?.stepResults)
        XCTAssertEqual(steps.count, 2)

        // Network step: blocked.example must be stripped from BOTH extractResult.jsonResult AND step.message!
        let netStep = steps[0]
        XCTAssertEqual(netStep.extractResult?.rowCount, 1)
        let netJson = try XCTUnwrap(netStep.extractResult?.jsonResult)
        XCTAssertTrue(netJson.contains("allowed.example"))
        XCTAssertFalse(netJson.contains("blocked.example"))
        XCTAssertEqual(netStep.message, netJson)
        XCTAssertFalse(netStep.message?.contains("blocked.example") == true)

        // Console step: blocked iframe & missing-frameOrigin dropped, Bearer token sanitized in BOTH jsonResult & message!
        let conStep = steps[1]
        XCTAssertEqual(conStep.extractResult?.rowCount, 1)
        let conJson = try XCTUnwrap(conStep.extractResult?.jsonResult)
        XCTAssertFalse(conJson.contains("secret-iframe-leak"))
        XCTAssertFalse(conJson.contains("no-origin-leak"))
        XCTAssertFalse(conJson.contains("sk-live-secret9876543210"), "Unsanitized secret leaked in console extractResult: \(conJson)")
        XCTAssertEqual(conStep.message, conJson)
        XCTAssertFalse(conStep.message?.contains("secret-iframe-leak") == true)
        XCTAssertFalse(conStep.message?.contains("sk-live-secret9876543210") == true)
    }

    // MARK: - 5. Bugs #2 & #4 Regressions: Never Track Personal Active Tab & Preserve loading on nil

    func testPersonalActiveTabNeverTracksAsLastActiveAndTabUrlPreservesLoadingState() async throws {
        TargetRulesStore.shared.update(TargetRules(deniedSites: ["blocked.example"]), persist: false)
        let keyDir = makeTemporaryBridgeKeyDirectory()
        defer { try? FileManager.default.removeItem(at: keyDir) }

        let bridge = ChromeExtensionBridge(port: 0, pairingStore: BridgePairingStore(directory: keyDir))
        bridge.baseCommandTimeoutSeconds = 3
        bridge.start()
        defer { bridge.stop() }

        let port = await waitForListeningPort(of: bridge)
        let key = try XCTUnwrap(bridge.pairingKeyText().flatMap(BridgeKey.init(text:)))
        let wsTask = try await connectAuthenticatedMockExtension(port: port, key: key, profileName: "PersonalTabProf")
        defer { wsTask.cancel(with: .goingAway, reason: nil) }
        let ready = await waitForBridgeCondition { bridge.connectedProfiles().first?.profileName == "PersonalTabProf" }
        XCTAssertTrue(ready)

        // 1. tabs_snapshot with ONLY personal active tab (no lastTabId, no usemac: true) must NOT set lastActiveTabId!
        try await sendBridgeJSON([
            "type": "tabs_snapshot",
            "tabs": [
                ["tabId": 1, "url": "https://personal.example/", "loading": false, "active": true, "usemac": false]
            ]
        ], on: wsTask)
        let cachedPersonal = await waitForBridgeCondition {
            bridge.liveCachedTabURL(profileQuery: "PersonalTabProf", tabId: 1)?.url == "https://personal.example/"
        }
        XCTAssertTrue(cachedPersonal)
        XCTAssertNil(bridge.liveLastActiveTabId(profileQuery: "PersonalTabProf"), "Personal active tab must NEVER become lastActiveTabId")

        // 2. tab_url with active: true on personal tab must NOT populate lastActiveTabId either!
        try await sendBridgeJSON([
            "type": "tab_url",
            "tabId": 2,
            "url": "https://personal2.example/",
            "active": true,
            "loading": false
        ], on: wsTask)
        let cachedPersonal2 = await waitForBridgeCondition {
            bridge.liveCachedTabURL(profileQuery: "PersonalTabProf", tabId: 2)?.url == "https://personal2.example/"
        }
        XCTAssertTrue(cachedPersonal2)
        XCTAssertNil(bridge.liveLastActiveTabId(profileQuery: "PersonalTabProf"), "tab_url active:true must NEVER populate lastActiveTabId")

        // 3. Bug #4: loading: true followed by tab_url with loading omitted (nil) MUST keep loading=true (cache miss)!
        try await sendBridgeJSON([
            "type": "tab_url",
            "tabId": 3,
            "url": "https://safe.example/",
            "loading": true
        ], on: wsTask)
        // Send title/url update with `loading` omitted while still navigating
        try await sendBridgeJSON([
            "type": "tab_url",
            "tabId": 3,
            "url": "https://safe.example/",
            "title": "Redirecting..."
        ], on: wsTask)
        // Also test brand-new tab with pendingUrl and omitted loading -> must be treated as loading!
        try await sendBridgeJSON([
            "type": "tab_url",
            "tabId": 4,
            "url": "about:blank",
            "pendingUrl": "https://blocked.example/vault"
        ], on: wsTask)
        let sawUrls = await waitForBridgeCondition {
            bridge.cachedTabURLs(profileQuery: "PersonalTabProf")[4] == "https://blocked.example/vault"
        }
        XCTAssertTrue(sawUrls)
        XCTAssertNil(bridge.liveCachedTabURL(profileQuery: "PersonalTabProf", tabId: 3), "loading==nil must NOT clear prior loading==true")
        XCTAssertNil(bridge.liveCachedTabURL(profileQuery: "PersonalTabProf", tabId: 4), "pendingUrl with loading==nil must stay loading==true")

        // Once explicit loading: false arrives, cache becomes valid again.
        try await sendBridgeJSON([
            "type": "tab_url",
            "tabId": 3,
            "url": "https://settled.example/",
            "loading": false
        ], on: wsTask)
        let settled = await waitForBridgeCondition {
            bridge.liveCachedTabURL(profileQuery: "PersonalTabProf", tabId: 3)?.url == "https://settled.example/"
        }
        XCTAssertTrue(settled)
    }

    // MARK: - 6. Bug #3 Regression: Handshake `ready` Always Precedes `site_rules` Even Under Concurrent Rule Update

    func testHandleAuthSendsReadyBeforeConcurrentSiteRulesUpdate() async throws {
        TargetRulesStore.shared.update(TargetRules(deniedSites: ["v1.example"]), persist: false)
        let keyDir = makeTemporaryBridgeKeyDirectory()
        defer { try? FileManager.default.removeItem(at: keyDir) }

        let bridge = ChromeExtensionBridge(port: 0, pairingStore: BridgePairingStore(directory: keyDir))
        bridge.baseCommandTimeoutSeconds = 3
        // Trigger a TargetRules update DURING ownedTabIdsProvider (the exact race window in Bug #3!).
        bridge.setOwnedTabIdsProvider { _ in
            TargetRulesStore.shared.update(TargetRules(deniedSites: ["v2.example"]), persist: false)
            bridge.pushSiteRulesToAllSessions(TargetRules(deniedSites: ["v2.example"]))
            return [42]
        }
        bridge.start()
        defer { bridge.stop() }

        let port = await waitForListeningPort(of: bridge)
        let key = try XCTUnwrap(bridge.pairingKeyText().flatMap(BridgeKey.init(text:)))
        let wsTask = try openMockExtensionSocket(port: port)
        defer { wsTask.cancel(with: .goingAway, reason: nil) }

        let nonce = BridgeAuth.randomNonceHex()
        try await sendBridgeJSON([
            "type": "hello", "protocol": 2, "extensionVersion": "1.6.0",
            "profileName": "RaceProf", "clientNonce": nonce, "hasKey": true,
            "capabilities": ["site_rules"]
        ], on: wsTask)
        let challenge = try await receiveBridgeJSON(from: wsTask)
        let serverNonce = try XCTUnwrap(challenge["serverNonce"] as? String)
        try await sendBridgeJSON([
            "type": "auth",
            "clientProof": BridgeAuth.clientProof(key: key, clientNonce: nonce, serverNonce: serverNonce)
        ], on: wsTask)

        // First post-auth frame MUST be `ready` (NEVER `site_rules` ahead of `ready`), and it MUST carry the latest v2 rules + ownedTabIds!
        let firstFrame = try await receiveBridgeJSON(from: wsTask)
        XCTAssertEqual(firstFrame["type"] as? String, "ready", "site_rules must NEVER overtake ready during handshake!")
        let rulesDict = try XCTUnwrap(firstFrame["siteRules"] as? [String: Any])
        XCTAssertEqual(rulesDict["deniedSites"] as? [String], ["v2.example"])
        XCTAssertEqual(firstFrame["ownedTabIds"] as? [Int], [42])
    }

    // MARK: - 7. Bug #8 Regression: includeOffscreen, captureSemanticTargets & Default axDiffMode Mapping

    func testWireParityIncludeOffscreenCaptureSemanticTargetsAndDefaultAXDiffModes() async throws {
        TargetRulesStore.shared.update(TargetRules(), persist: false)
        let keyDir = makeTemporaryBridgeKeyDirectory()
        defer { try? FileManager.default.removeItem(at: keyDir) }

        let bridge = ChromeExtensionBridge(port: 0, pairingStore: BridgePairingStore(directory: keyDir))
        bridge.baseCommandTimeoutSeconds = 3
        bridge.start()
        defer { bridge.stop() }

        let port = await waitForListeningPort(of: bridge)
        let key = try XCTUnwrap(bridge.pairingKeyText().flatMap(BridgeKey.init(text:)))
        let wsTask = try await connectAuthenticatedMockExtension(port: port, key: key, profileName: "WireParityProf", capabilities: ["cdp_ax"])
        defer { wsTask.cancel(with: .goingAway, reason: nil) }
        let ready = await waitForBridgeCondition { bridge.connectedProfiles().first?.profileName == "WireParityProf" }
        XCTAssertTrue(ready)

        // Build > 1.5 KB CDP AX tree with an offscreen footer button so auto-diff gate (>1024 B) would trigger if `.auto` were misused.
        var bigAxNodes: [[String: Any]] = [
            ["id": "top:ax:1", "nodeId": "top:ax:1", "role": "RootWebArea", "name": "Big Page", "childIds": (1...40).map { "@b\($0)" } + ["@b41"]]
        ]
        for i in 1...40 {
            bigAxNodes.append([
                "id": "@b\(i)", "nodeId": "@b\(i)", "refId": "@b\(i)", "backendNodeId": 200 + i,
                "role": "button", "name": "Interactive Action Button Number \(i) Description"
            ])
        }
        bigAxNodes.append([
            "id": "@b41", "nodeId": "@b41", "refId": "@b41", "backendNodeId": 299,
            "role": "button", "name": "Offscreen Footer Button", "offscreen": true
        ])

        let recorded = RecordedMessages()
        let responder = Task {
            while !Task.isCancelled {
                guard let obj = try? await receiveBridgeJSON(from: wsTask) else { break }
                recorded.append(obj)
                guard (obj["type"] as? String) == "request",
                      let id = obj["id"] as? String,
                      let command = obj["command"] as? String else { continue }
                let snap: [String: Any] = [
                    "app": ["pid": 0, "name": "Chrome (WireParityProf)", "isActive": false, "isHidden": false],
                    "timestampMs": 1000, "latencyMs": 1.0, "fromHotCache": false, "elements": [],
                    "axNodes": bigAxNodes
                ]
                if command == "act" {
                    try? await sendBridgeJSON([
                        "type": "response", "id": id, "ok": true, "tabId": 90,
                        "profileName": "WireParityProf", "url": "https://parity.example/list", "title": "Big Page",
                        "actionResult": [
                            "success": true, "totalLatencyMs": 1.0,
                            "stepResults": [["index": 0, "action": "click", "success": true, "mechanism": "cdp", "latencyMs": 1.0]],
                            "observation": snap
                        ]
                    ], on: wsTask)
                } else {
                    try? await sendBridgeJSON([
                        "type": "response", "id": id, "ok": true, "tabId": 90,
                        "profileName": "WireParityProf", "url": "https://parity.example/list", "title": "Big Page",
                        "snapshot": snap
                    ], on: wsTask)
                }
            }
        }
        defer { responder.cancel() }

        // 1. browser_open forwards includeOffscreen & captureSemanticTargets and defaults to `.full`.
        let openResp = await bridge.open(BrowserOpenParams(
            url: "https://parity.example/list",
            profile: "WireParityProf",
            captureSemanticTargets: true,
            includeOffscreen: true
        ))
        XCTAssertTrue(openResp.ok)
        let openWire = try XCTUnwrap(recorded.all.first { ($0["command"] as? String) == "open" })
        XCTAssertEqual(openWire["includeOffscreen"] as? Bool, true)
        XCTAssertEqual(openWire["captureSemanticTargets"] as? Bool, true)
        XCTAssertEqual(openResp.snapshot?.axOutlineIsDiff, false)
        XCTAssertTrue(openResp.snapshot?.axOutline?.contains("@b41 btn Offscreen Footer Button") == true, "includeOffscreen=true must render offscreen nodes in axOutline")

        // 2. Explicit 2nd browser_observe (axDiffMode=nil, includeDiff=nil) MUST default to `.full` (NEVER "No changes.")!
        let obsFull = await bridge.observe(BrowserObserveParams(profile: "WireParityProf", tabId: 90, includeOffscreen: false))
        XCTAssertTrue(obsFull.ok)
        XCTAssertEqual(obsFull.snapshot?.axOutlineIsDiff, false)
        XCTAssertNotEqual(obsFull.snapshot?.axOutline, "No changes.", "Explicit 2nd browser_observe must emit full outline, not No changes.")
        XCTAssertTrue(obsFull.snapshot?.axOutline?.contains("@b1 btn Interactive Action Button Number 1") == true)
        XCTAssertFalse(obsFull.snapshot?.axOutline?.contains("Offscreen Footer Button") == true)

        // 3. Explicit browser_observe(includeDiff: true) maps to `.diff` -> emits "No changes." + axOutlineIsDiff == true!
        let obsDiff = await bridge.observe(BrowserObserveParams(profile: "WireParityProf", tabId: 90, includeDiff: true))
        XCTAssertTrue(obsDiff.ok)
        XCTAssertEqual(obsDiff.snapshot?.axOutline, "No changes.")
        XCTAssertEqual(obsDiff.snapshot?.axOutlineIsDiff, true)

        // 4. browser_act(observationMode: .full) emits full outline; browser_act(observationMode: .delta) emits diff + forwards includeOffscreen!
        let actFull = await bridge.act(BrowserActParams(
            profile: "WireParityProf", tabId: 90,
            steps: [ActionStep(action: .click, elementId: "@b1")],
            observationMode: .full,
            includeOffscreen: true
        ))
        XCTAssertTrue(actFull.ok)
        XCTAssertEqual(actFull.actionResult?.observation?.axOutlineIsDiff, false)
        XCTAssertTrue(actFull.actionResult?.observation?.axOutline?.contains("@b41 btn Offscreen Footer Button") == true)

        let actDelta = await bridge.act(BrowserActParams(
            profile: "WireParityProf", tabId: 90,
            steps: [ActionStep(action: .click, elementId: "@b1")],
            observationMode: .delta,
            includeOffscreen: true
        ))
        XCTAssertTrue(actDelta.ok)
        XCTAssertEqual(actDelta.actionResult?.observation?.axOutlineIsDiff, true)
        XCTAssertEqual(actDelta.actionResult?.observation?.axOutline, "No changes.")
        let actWire = try XCTUnwrap(recorded.all.last { ($0["command"] as? String) == "act" })
        XCTAssertEqual(actWire["includeOffscreen"] as? Bool, true)
    }

    // MARK: - 8. Bug #9 Regression: Direct browser_open to askSites Prompts Exactly ONCE

    func testDirectBrowserOpenToAskSitePromptsOnlyOnceWhenExtensionDefersForAsk() async throws {
        TargetRulesStore.shared.update(TargetRules(askSites: ["bank.example"]), persist: false)
        let keyDir = makeTemporaryBridgeKeyDirectory()
        defer { try? FileManager.default.removeItem(at: keyDir) }

        let service = UseMacEngineService(
            socketPath: "/tmp/usemac-bug9-\(UUID().uuidString.prefix(8)).sock",
            extensionPort: 0,
            bridgeKeyDirectory: keyDir
        )
        service.approvals.timeoutInterval = 3
        service.chromeBridge.baseCommandTimeoutSeconds = 3
        service.chromeBridge.start()
        defer { service.chromeBridge.stop() }

        let port = await waitForListeningPort(of: service.chromeBridge)
        let key = try XCTUnwrap(service.bridgePairingKeyText().flatMap(BridgeKey.init(text:)))
        let wsTask = try await connectAuthenticatedMockExtension(port: port, key: key, profileName: "AskOnceProf", capabilities: ["site_rules"])
        defer { wsTask.cancel(with: .goingAway, reason: nil) }
        let ready = await waitForBridgeCondition { service.chromeBridge.connectedProfiles().first?.profileName == "AskOnceProf" }
        XCTAssertTrue(ready)

        let responder = Task {
            while !Task.isCancelled {
                guard let obj = try? await receiveBridgeJSON(from: wsTask) else { break }
                guard (obj["type"] as? String) == "request",
                      let id = obj["id"] as? String,
                      let command = obj["command"] as? String else { continue }
                if command == "open" {
                    try? await sendBridgeJSON([
                        "type": "response", "id": id, "ok": true, "tabId": 61,
                        "profileName": "AskOnceProf", "url": "https://bank.example/transfer",
                        "title": "Bank", "deferredMutationsForRule": "ask"
                    ], on: wsTask)
                } else if command == "tabs" {
                    try? await sendBridgeJSON([
                        "type": "response", "id": id, "ok": true, "profileName": "AskOnceProf",
                        "tabs": [["tabId": 61, "title": "Bank", "url": "https://bank.example/transfer", "active": true, "usemac": true]]
                    ], on: wsTask)
                } else if command == "act" {
                    try? await sendBridgeJSON([
                        "type": "response", "id": id, "ok": true, "tabId": 61,
                        "profileName": "AskOnceProf", "url": "https://bank.example/transfer",
                        "actionResult": [
                            "success": true, "totalLatencyMs": 1.0,
                            "stepResults": [["index": 0, "action": "click", "success": true, "mechanism": "cdp", "latencyMs": 1.0]]
                        ]
                    ], on: wsTask)
                }
            }
        }
        defer { responder.cancel() }

        let promptCount = OSAllocatedUnfairLock(initialState: 0)
        let pending = Task {
            await service.handle(RPCRequest(
                method: .browserOpen,
                browserOpen: BrowserOpenParams(
                    url: "https://bank.example/transfer",
                    profile: "AskOnceProf",
                    steps: [ActionStep(action: .click, elementId: "@b1")]
                )
            ))
        }

        // Approve the single pre-open Ask prompt; if a 2nd prompt appears, the test will NOT approve it and will fail/count it!
        let sawFirst = await waitForBridgeCondition { service.approvals.currentPrompt != nil }
        XCTAssertTrue(sawFirst)
        if let first = service.approvals.currentPrompt {
            promptCount.withLock { $0 += 1 }
            XCTAssertTrue(service.approvals.decide(
                promptId: first.id,
                decision: .allowOnce,
                click: .init(sourcePid: 0, downTime: 1, upTime: 1.1)
            ))
        }

        let resp = await pending.value
        XCTAssertTrue(resp.ok, "Direct browser_open to askSites must NOT prompt a second time: \(String(describing: resp.error))")
        XCTAssertEqual(promptCount.withLock { $0 }, 1)
        XCTAssertNil(service.approvals.currentPrompt)
    }

    // MARK: - 9. Bug #12 Regression: Stale / Closed-Tab Frame Cannot Resurrect cachedFramesByTab

    func testClosedTabDoesNotResurrectCachedFrameFromConcurrentIOQueue() async throws {
        TargetRulesStore.shared.update(TargetRules(), persist: false)
        let keyDir = makeTemporaryBridgeKeyDirectory()
        defer { try? FileManager.default.removeItem(at: keyDir) }

        let bridge = ChromeExtensionBridge(port: 0, pairingStore: BridgePairingStore(directory: keyDir))
        bridge.baseCommandTimeoutSeconds = 3
        bridge.start()
        defer { bridge.stop() }

        let port = await waitForListeningPort(of: bridge)
        let key = try XCTUnwrap(bridge.pairingKeyText().flatMap(BridgeKey.init(text:)))
        let wsTask = try await connectAuthenticatedMockExtension(port: port, key: key, profileName: "FrameEpochProf")
        defer { wsTask.cancel(with: .goingAway, reason: nil) }
        let ready = await waitForBridgeCondition { bridge.connectedProfiles().first?.profileName == "FrameEpochProf" }
        XCTAssertTrue(ready)

        let jpeg = try renderTestJPEG(width: 1200, height: 800, fill: (0.2, 0.4, 0.6))
        let b64 = jpeg.base64EncodedString()

        let responder = Task {
            while !Task.isCancelled {
                guard let obj = try? await receiveBridgeJSON(from: wsTask) else { break }
                guard (obj["type"] as? String) == "request",
                      let id = obj["id"] as? String,
                      let command = obj["command"] as? String else { continue }
                if command == "screenshot" {
                    // Send screenshot response immediately followed by tab_url removed: true!
                    try? await sendBridgeJSON([
                        "type": "response", "id": id, "ok": true, "tabId": 303,
                        "profileName": "FrameEpochProf", "url": "https://ephemeral.example/",
                        "screenshotBase64": b64, "screenshotWidth": 1200, "screenshotHeight": 800
                    ], on: wsTask)
                    try? await sendBridgeJSON([
                        "type": "tab_url", "tabId": 303, "removed": true
                    ], on: wsTask)
                }
            }
        }
        defer { responder.cancel() }

        let resp = await bridge.screenshot(BrowserScreenshotParams(profile: "FrameEpochProf", tabId: 303))
        XCTAssertTrue(resp.ok)

        // Wait briefly for both ioQueue write and tab_url removal to settle, then verify tab 303 is NOT cached!
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(bridge.latestFrame(profileQuery: "FrameEpochProf", tabId: 303), "Closed tab must never retain or resurrect a cached frame")
    }
}
