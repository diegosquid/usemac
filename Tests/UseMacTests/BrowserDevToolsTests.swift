import Foundation
import XCTest
@testable import UseMacEngine
@testable import UseMacProtocol

final class BrowserDevToolsTests: XCTestCase {
    private let mobile = BrowserEmulationParams(touch: true, colorScheme: "dark")
    private let tab = Wave2MockBrowser.tabId

    func testInvalidEmulationRejectedBeforeBrowserOpenActAndBatch() async throws {
        try await withWave2MockBrowser { engine, browser in
            // UseMac never resizes a tab: a viewport request is refused before anything reaches Chrome.
            let invalid = try JSONDecoder().decode(BrowserEmulationParams.self, from: Data(#"{"width":390,"height":844}"#.utf8))
            let requests: [RPCRequest] = [
                .init(method: .browserOpen, browserOpen: .init(url: browser.url, emulation: invalid)),
                .init(method: .browserAct, browserAct: .init(tabId: tab, steps: [], emulation: invalid)),
                .init(method: .browserBatch, browserBatch: .init(urls: [browser.url], emulation: invalid))
            ]
            for request in requests {
                let response = await engine.handle(request)
                XCTAssertEqual(response.error?.code, "INVALID_ARGUMENT", request.method.rawValue)
                XCTAssertTrue(response.error?.message.contains("never changes a tab's viewport") == true, request.method.rawValue)
            }
            XCTAssertTrue(browser.commands.isEmpty)
        }
    }

    func testEmulationResetIsAMutationInGlobalReadOnlyAcrossEntryPoints() async throws {
        try await withWave2MockBrowser { engine, browser in
            engine.setGovernancePolicy(.readOnly)
            let reset = BrowserEmulationParams(preset: "reset")
            let requests: [RPCRequest] = [
                .init(method: .browserOpen, browserOpen: .init(url: browser.url, emulation: reset)),
                .init(method: .browserAct, browserAct: .init(tabId: tab, steps: [], emulation: reset)),
                .init(method: .browserBatch, browserBatch: .init(urls: [browser.url], emulation: reset))
            ]
            for request in requests {
                let response = await engine.handle(request)
                XCTAssertEqual(response.error?.code, "POLICY_BLOCKED", request.method.rawValue)
            }
            XCTAssertTrue(browser.commands.isEmpty)
        }
    }

    func testExplicitReadOnlyActDoesNotDispatchEmulation() async throws {
        try await withWave2MockBrowser { engine, browser in
            let response = await engine.handle(.init(
                method: .browserAct, browserAct: .init(tabId: tab, steps: [], readOnly: true, emulation: mobile)
            ))
            XCTAssertEqual(response.error?.code, "POLICY_BLOCKED")
            XCTAssertTrue(browser.commands.isEmpty)
        }
    }

    func testEmulationAndLegacyDialogBothWorkWithEmptySteps() async throws {
        try await withWave2MockBrowser { engine, browser in
            let first = await engine.handle(.init(method: .browserAct, browserAct: .init(tabId: tab, steps: [], emulation: mobile)))
            XCTAssertTrue(first.ok)
            let second = await engine.handle(.init(method: .browserAct, browserAct: .init(tabId: tab, steps: [], dialogAction: "dismiss")))
            XCTAssertTrue(second.ok)
            XCTAssertEqual(browser.commands, ["act", "act"])
            XCTAssertEqual(browser.emulations, ["act:dark"])
            XCTAssertEqual(browser.dialogActions, ["dismiss"])
            XCTAssertTrue(browser.actionSelectors.isEmpty)
        }
    }

    func testOpenAndBatchPassEmulationOnUngovernedDestinations() async throws {
        try await withWave2MockBrowser { engine, browser in
            let opened = await engine.handle(.init(method: .browserOpen, browserOpen: .init(url: browser.url, emulation: mobile)))
            XCTAssertTrue(opened.ok)
            let batch = await engine.handle(.init(method: .browserBatch, browserBatch: .init(urls: [browser.url], emulation: mobile)))
            XCTAssertTrue(batch.browserBatchResult?.results.first?.success == true)
            XCTAssertEqual(browser.emulations, ["open:dark", "open:dark"])
        }
    }

    func testReadOnlyRedirectNeverReceivesDeferredEmulation() async throws {
        let rules = TargetRules(readOnlySites: ["readonly.example"])
        try await withWave2MockBrowser(rules: rules) { engine, browser in
            browser.redirectURL = "https://readonly.example/"
            let response = await engine.handle(.init(method: .browserOpen, browserOpen: .init(
                url: "https://approved.example/", emulation: mobile
            )))
            XCTAssertEqual(response.error?.code, "POLICY_BLOCKED")
            XCTAssertEqual(browser.commands.filter { $0 == "open" }, ["open"])
            XCTAssertTrue(browser.emulations.isEmpty)
        }
    }

    func testAskRedirectApprovesAfterOpenAndBeforeEmulation() async throws {
        let rules = TargetRules(askSites: ["review.example"])
        try await withWave2MockBrowser(rules: rules) { engine, browser in
            engine.approvals.timeoutInterval = 2
            browser.redirectURL = "https://review.example/"
            let mobile = self.mobile
            let pending = Task {
                await engine.handle(.init(method: .browserOpen, browserOpen: .init(url: "https://approved.example/", emulation: mobile)))
            }
            let shown = await waitForBridgeCondition { engine.approvals.currentPrompt != nil }
            XCTAssertTrue(shown)
            let prompt = try XCTUnwrap(engine.approvals.currentPrompt)
            XCTAssertTrue(prompt.steps.contains("Change browser emulation"))
            XCTAssertEqual(browser.commands.filter { $0 == "open" }, ["open"])
            XCTAssertTrue(browser.emulations.isEmpty)
            XCTAssertTrue(engine.approvals.decide(promptId: prompt.id, decision: .allowOnce,
                                                  click: .init(sourcePid: 0, downTime: 2, upTime: 2.1)))
            let result = await pending.value
            XCTAssertTrue(result.ok, result.error?.message ?? "")
            XCTAssertEqual(browser.emulations, ["act:dark"])
        }
    }

    func testLegacyExtensionRejectsUnsupportedCapabilitiesWithoutSendingCommands() async throws {
        try await withWave2MockBrowser(capabilities: []) { engine, browser in
            XCTAssertEqual(engine.chromeBridge.capabilities(forProfileQuery: "Wave2"), [])
            let rejected = await engine.handle(.init(method: .browserOpen, browserOpen: .init(url: browser.url, emulation: mobile)))
            let console = await engine.handle(.init(method: .browserExtract, browserExtract: .init(tabId: tab, mode: "console")))
            let recorder = await engine.chromeBridge.startRecording(recorderId: "old-recorder", generation: 1, tabId: tab, profileQuery: "Wave2")
            for result in [rejected, console] {
                XCTAssertEqual(result.error?.code, "INVALID_ARGUMENT")
                XCTAssertTrue(result.error?.message.contains("browser_reload_extension") == true)
            }
            XCTAssertFalse(recorder.ok)
            XCTAssertTrue(recorder.error?.contains("browser_reload_extension") == true)
            XCTAssertTrue(browser.commands.isEmpty)
        }
    }

    func testBatchConsoleErrorsAreRedactedAndDroppedWithoutProvenanceUnderSiteRules() async throws {
        try await withWave2MockBrowser { engine, browser in
            browser.consoleErrors = ["[exception] https://approved.example/?access_token=private-value"]
            let request = RPCRequest(method: .browserAct, browserAct: .init(tabId: tab, steps: [.init(action: .wait)]))
            let open = await engine.handle(request)
            let errors = try XCTUnwrap(open.actionResult?.consoleErrors)
            XCTAssertEqual(errors.count, 1)
            XCTAssertFalse(errors[0].contains("private-value"))

            TargetRulesStore.shared.update(TargetRules(deniedSites: ["blocked.example"]), persist: false)
            let governed = await engine.handle(request)
            XCTAssertTrue(governed.ok)
            XCTAssertNil(governed.actionResult?.consoleErrors)
        }
    }

    func testConsoleExtractFiltersOriginsRedactsAndAuditsOnlyCount() async throws {
        let rules = TargetRules(deniedSites: ["blocked.example"])
        try await withWave2MockBrowser(rules: rules) { engine, browser in
            let allowed = BrowserConsoleEntry(seq: 1, level: .error, source: "exception",
                text: "password=private-password", url: browser.url + "?access_token=private-url",
                stack: "Bearer privateBearerToken", timestampMs: 1, frameOrigin: browser.url)
            let blockedURL = BrowserConsoleEntry(seq: 2, level: .error, source: "exception",
                text: "blocked URL", url: "https://blocked.example/", timestampMs: 2, frameOrigin: browser.url)
            let blockedFrame = BrowserConsoleEntry(seq: 3, level: .error, source: "exception",
                text: "blocked frame", url: browser.url, timestampMs: 3, frameOrigin: "https://blocked.example/")
            let unknown = BrowserConsoleEntry(seq: 4, level: .error, source: "exception",
                text: "unknown origin", url: nil, timestampMs: 4)
            browser.consolePayload = .init(entries: [allowed, blockedURL, blockedFrame, unknown], droppedCount: 2, repeatedCount: 1)
            engine.setGovernancePolicy(.readOnly)
            let response = await engine.handle(.init(method: .browserExtract, browserExtract: .init(tabId: tab, mode: "console", level: "error")))
            XCTAssertTrue(response.ok, response.error?.message ?? "")
            XCTAssertEqual(browser.extractLevels, ["error"])
            XCTAssertEqual(response.browserExtract?.rowCount, 1)
            let json = try XCTUnwrap(response.browserExtract?.jsonResult)
            let payload = try JSONDecoder().decode(BrowserConsoleExtractPayload.self, from: Data(json.utf8))
            XCTAssertEqual(payload.entries.map(\.seq), [1])
            XCTAssertEqual(payload.droppedCount, 2)
            for forbidden in ["private-password", "private-url", "privateBearerToken", "blocked frame", "unknown origin"] {
                XCTAssertFalse(json.contains(forbidden))
            }
            XCTAssertEqual(engine.recentAuditEntries(limit: 1).first?.summary, "Extracted console logs (1 entries)")
        }
    }

    func testRuntimeValidationRejectsUnsafeInterpolatedSkillBeforeWire() async throws {
        try await withWave2MockBrowser { engine, browser in
            let name = "Navigate skill"
            try engine.skillStore.save(.init(name: name, target: "browser", steps: [.init(action: .navigate, url: "{{url}}")]))
            let response = await engine.handle(.init(method: .skillRun, skillRun: .init(
                name: name, params: ["url": "javascript:document.title"], profile: "Wave2", tabId: tab
            )))
            XCTAssertEqual(response.error?.code, "INVALID_REQUEST")
            XCTAssertTrue(response.error?.message.contains("Step 1") == true)
            XCTAssertTrue(browser.commands.isEmpty)
            XCTAssertEqual(engine.skillStore.get(name: name)?.runCount, 0)
        }
    }

    func testSuccessfulActionAndOpenTracesLinkToExactAuditEntry() async throws {
        try await withWave2MockBrowser { engine, browser in
            let open = await engine.handle(.init(method: .browserOpen, browserOpen: .init(url: browser.url)))
            XCTAssertTrue(open.ok)
            let openAudit = try XCTUnwrap(engine.recentAuditEntries(limit: 1).first)
            let step = ActionStep(action: .click, selector: "#submit")
            let act = await engine.handle(.init(method: .browserAct, browserAct: .init(tabId: tab, steps: [step])))
            XCTAssertTrue(act.ok)
            let actAudit = try XCTUnwrap(engine.recentAuditEntries(limit: 1).first)
            XCTAssertEqual(openAudit.method, "browser_open")
            XCTAssertEqual(actAudit.method, "browser_act")
            let openTrace = engine.sessionTraces.records(forAuditEntryIds: [openAudit.id], taskId: nil)
            let actTrace = engine.sessionTraces.records(forAuditEntryIds: [actAudit.id], taskId: nil)
            XCTAssertEqual(openTrace.map(\.auditEntryId), [openAudit.id])
            XCTAssertEqual(openTrace.first?.steps.first?.step.action, .openURL)
            XCTAssertEqual(actTrace.map(\.auditEntryId), [actAudit.id])
            XCTAssertEqual(actTrace.first?.steps.first?.resolvedTarget?.selector, "#submit")
        }
    }

    func testRecorderAcknowledgementsAndEventsAreBoundToIdentityAndGeneration() async throws {
        try await withWave2MockBrowser { engine, browser in
            let received = expectation(description: "Only the matching recording event is forwarded")
            received.assertForOverFulfill = true
            engine.chromeBridge.onRecordedEvent = { event in
                XCTAssertEqual(event.generation, 5)
                XCTAssertEqual(event.seq, 2)
                received.fulfill()
            }
            let recording = await engine.chromeBridge.startRecording(recorderId: "capture", generation: 5, tabId: tab, profileQuery: "Wave2")
            XCTAssertTrue(recording.ok, recording.error ?? "")
            try await browser.sendRecordedEvent(recorderId: "capture", generation: 4, seq: 1)
            try await browser.sendRecordedEvent(recorderId: "capture", generation: 5, seq: 2)
            try await browser.sendRecordedEvent(recorderId: "capture", generation: 5, seq: 2)
            await fulfillment(of: [received], timeout: 1)
            let stop = await engine.chromeBridge.stopRecording(recorderId: "capture", profileQuery: "Wave2")
            XCTAssertTrue(stop)
            XCTAssertEqual(browser.commands, ["record_start", "record_stop"])
        }
    }
}

// Authenticated, in-process fixture for the actual Swift WebSocket dispatch paths. Tests control the tab metadata
// and messages, while the engine still drives capability checks, approval, splitting, audit, and task lifecycle.
final class Wave2MockBrowser: @unchecked Sendable {
    static let tabId = 76
    let socket: URLSessionWebSocketTask
    private let lock = NSLock()
    private var state = State()

    private struct State {
        var url = "https://approved.example/"
        var redirectURL: String?
        var ignoreInlineSteps = false
        var removed = false
        var commands: [String] = []
        var selectors: [String] = []
        var emulations: [String] = []
        var dialogActions: [String] = []
        var extractLevels: [String] = []
        var consoleErrors: [String]?
        var consolePayload = BrowserConsoleExtractPayload(entries: [], droppedCount: 0, repeatedCount: 0)
    }

    init(socket: URLSessionWebSocketTask) { self.socket = socket }
    var commands: [String] { lock.withLock { state.commands } }
    var actionSelectors: [String] { lock.withLock { state.selectors } }
    var emulations: [String] { lock.withLock { state.emulations } }
    var dialogActions: [String] { lock.withLock { state.dialogActions } }
    var extractLevels: [String] { lock.withLock { state.extractLevels } }
    var url: String {
        get { lock.withLock { state.url } }
        set { lock.withLock { state.url = newValue } }
    }
    var redirectURL: String? {
        get { lock.withLock { state.redirectURL } }
        set { lock.withLock { state.redirectURL = newValue } }
    }
    var ignoreInlineSteps: Bool {
        get { lock.withLock { state.ignoreInlineSteps } }
        set { lock.withLock { state.ignoreInlineSteps = newValue } }
    }
    var consoleErrors: [String]? {
        get { lock.withLock { state.consoleErrors } }
        set { lock.withLock { state.consoleErrors = newValue } }
    }
    var consolePayload: BrowserConsoleExtractPayload {
        get { lock.withLock { state.consolePayload } }
        set { lock.withLock { state.consolePayload = newValue } }
    }

    func removeTab() async throws {
        lock.withLock { state.removed = true }
        try await sendBridgeJSON(["type": "tab_url", "tabId": Self.tabId, "removed": true], on: socket)
    }

    func sendRecordedEvent(recorderId: String, generation: UInt64, seq: Int) async throws {
        try await sendBridgeJSON(["type": "recorded_event", "event": [
            "recorderId": recorderId, "generation": generation, "seq": seq, "tabId": Self.tabId,
            "kind": "click", "url": url, "timestampMs": seq
        ]], on: socket)
    }

    func serve() async {
        while !Task.isCancelled, let message = try? await receiveBridgeJSON(from: socket) {
            let type = message["type"] as? String ?? ""
            guard let id = message["id"] as? String else { continue }
            if type.hasPrefix("record_") {
                lock.withLock { state.commands.append(type) }
                try? await sendBridgeJSON([
                    "type": "record_ack", "id": id, "ok": true, "tabId": Self.tabId,
                    "recorderId": message["recorderId"] ?? "", "generation": message["generation"] ?? 0
                ], on: socket)
                continue
            }
            guard let command = message["command"] as? String else { continue }
            let response = lock.withLock { self.response(for: message, command: command, id: id) }
            try? await sendBridgeJSON(response, on: socket)
        }
    }

    private func response(for message: [String: Any], command: String, id: String) -> [String: Any] {
        state.commands.append(command)
        if let emulation = message["emulation"] as? [String: Any], let preset = (emulation["preset"] ?? emulation["colorScheme"]) as? String {
            state.emulations.append("\(command):\(preset)")
        }
        if let dialog = message["dialogAction"] as? String { state.dialogActions.append(dialog) }
        if let level = message["level"] as? String { state.extractLevels.append(level) }
        if command == "open" { state.url = state.redirectURL ?? (message["url"] as? String ?? state.url) }

        var response: [String: Any] = ["type": "response", "id": id, "ok": true, "profileName": "Wave2"]
        if command == "tabs" {
            response["tabs"] = state.removed ? [] : [[
                "tabId": Self.tabId, "windowId": 21, "url": state.url, "title": "Wave 2 test tab", "active": true,
                "usemac": true, "status": "complete"
            ]]
            if !state.removed { response["tabId"] = Self.tabId }
            return response
        }

        response["url"] = state.url
        response["tabId"] = Self.tabId
        response["title"] = "Wave 2 test tab"
        if command == "open" {
            response["createdTab"] = true
        }
        if command == "act" || (command == "open" && !state.ignoreInlineSteps && message["steps"] != nil) {
            let steps = message["steps"] as? [[String: Any]] ?? []
            let results: [[String: Any]] = steps.enumerated().map { index, step in
                var result: [String: Any] = [
                    "index": index, "action": step["action"] ?? "", "success": true, "mechanism": "mock", "latencyMs": 1
                ]
                if let selector = step["selector"] as? String {
                    state.selectors.append(selector)
                    result["resolvedSemanticTarget"] = ["selector": selector]
                }
                return result
            }
            var batch: [String: Any] = ["success": true, "totalLatencyMs": 1, "stepResults": results]
            if let errors = state.consoleErrors { batch["consoleErrors"] = errors }
            response["actionResult"] = batch
        }
        if command == "extract", message["mode"] as? String == "console",
           let json = try? JSONEncoder().encode(state.consolePayload) {
            response["extractResult"] = [
                "mode": "console", "tabId": Self.tabId, "url": state.url, "latencyMs": 1,
                "rowCount": state.consolePayload.entries.count, "jsonResult": String(decoding: json, as: UTF8.self)
            ]
        }
        return response
    }
}

func withWave2MockBrowser(
    trusted: Bool = true,
    capabilities: [String] = ["human_handoff", "emulation", "console", "recorder"],
    rules: TargetRules = .init(),
    _ body: (UseMacEngineService, Wave2MockBrowser) async throws -> Void
) async throws {
    let savedRules = TargetRulesStore.shared.rules
    TargetRulesStore.shared.update(rules, persist: false)
    let directory = makeTemporaryBridgeKeyDirectory()
    let engine = UseMacEngineService(
        extensionPort: 0, bridgeKeyDirectory: directory,
        skillStore: SkillStore(storageURL: directory.appendingPathComponent("skills.json")),
        sessionTraces: SessionTraceStore(directory: directory.appendingPathComponent("traces")),
        hasTrustedHandoffPresenter: trusted
    )
    engine.chromeBridge.start()
    defer {
        engine.chromeBridge.stop()
        engine.sessionTraces.flush()
        try? FileManager.default.removeItem(at: directory)
        TargetRulesStore.shared.update(savedRules, persist: false)
    }
    let port = await waitForListeningPort(of: engine.chromeBridge)
    let key = try XCTUnwrap(engine.bridgePairingKeyText().flatMap(BridgeKey.init(text:)))
    let socket = try openMockExtensionSocket(port: port)
    defer { socket.cancel(with: .goingAway, reason: nil) }
    let nonce = BridgeAuth.randomNonceHex()
    try await sendBridgeJSON([
        "type": "hello", "protocol": 2, "profileName": "Wave2", "extensionVersion": "0.8.0",
        "extensionInstanceId": "wave-two-extension", "clientNonce": nonce, "hasKey": true, "capabilities": capabilities
    ], on: socket)
    let challenge = try await receiveBridgeJSON(from: socket)
    let serverNonce = try XCTUnwrap(challenge["serverNonce"] as? String)
    try await sendBridgeJSON([
        "type": "auth", "clientProof": BridgeAuth.clientProof(key: key, clientNonce: nonce, serverNonce: serverNonce)
    ], on: socket)
    let ready = try await receiveBridgeJSON(from: socket)
    XCTAssertEqual(ready["type"] as? String, "ready")
    let browser = Wave2MockBrowser(socket: socket)
    let server = Task { await browser.serve() }
    defer { server.cancel() }
    do {
        try await body(engine, browser)
    } catch {
        await engine.shutdown()
        throw error
    }
    await engine.shutdown()
}
