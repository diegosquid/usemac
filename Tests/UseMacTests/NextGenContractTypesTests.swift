import Foundation
import XCTest
import UseMacProtocol

final class NextGenContractTypesTests: XCTestCase {
    func testHumanHandoffParamsDecodesOperationAndLegacyActionAlias() throws {
        let decoder = JSONDecoder()
        let mcp = try decoder.decode(HumanHandoffParams.self, from: Data("""
            {
              "action": "human_handoff", "operation": "await", "handoffId": "handoff-1",
              "reason": "Confirm sign-in", "title": "Sign in", "app": "Chrome",
              "window": "Account", "profile": "Work", "tabId": 14,
              "expectUrl": "/account", "expectText": "Welcome", "expectTitle": "Account",
              "selector": "main", "match": {"title": "Continue"},
              "timeoutMs": 30000, "waitSliceMs": 10000
            }
            """.utf8))
        XCTAssertEqual(mcp, HumanHandoffParams(
            operation: .await, handoffId: "handoff-1", reason: "Confirm sign-in", title: "Sign in",
            app: "Chrome", window: "Account", profile: "Work", tabId: 14, expectUrl: "/account",
            expectText: "Welcome", expectTitle: "Account", selector: "main",
            match: ElementMatch(title: "Continue"), timeoutMs: 30_000, waitSliceMs: 10_000
        ))
        let legacy = try decoder.decode(HumanHandoffParams.self, from: Data(#"{"action":"await"}"#.utf8))
        XCTAssertEqual(legacy.operation, .await)
        let encoded = try jsonObject(from: legacy)
        XCTAssertEqual(encoded["operation"] as? String, "await")
        XCTAssertNil(encoded["action"])
        try assertRoundTrip(mcp)
        let explicitNull = try decoder.decode(
            HumanHandoffParams.self, from: Data(#"{"operation":null,"action":"await"}"#.utf8)
        )
        XCTAssertNil(explicitNull.operation)
        XCTAssertThrowsError(try decoder.decode(
            HumanHandoffParams.self, from: Data(#"{"operation":"unknown","action":"await"}"#.utf8)
        ))
    }

    func testHumanHandoffParamsEffectiveOperationAndPredicate() {
        XCTAssertEqual(HumanHandoffParams().effectiveOperation, .start)
        XCTAssertEqual(HumanHandoffParams(handoffId: "").effectiveOperation, .start)
        XCTAssertEqual(HumanHandoffParams(handoffId: " \n").effectiveOperation, .start)
        XCTAssertEqual(HumanHandoffParams(handoffId: "handoff-1").effectiveOperation, .await)
        XCTAssertEqual(HumanHandoffParams(operation: .cancel, handoffId: "handoff-1").effectiveOperation, .cancel)
        XCTAssertNil(HumanHandoffParams().predicate)
        XCTAssertNil(HumanHandoffParams(
            expectUrl: " ", expectText: "\n", expectTitle: "\t", selector: "",
            match: ElementMatch(exact: true, index: 1)
        ).predicate)

        let match = ElementMatch(role: "AXButton", title: "Continue")
        let predicate = HumanHandoffPredicate(
            expectUrl: "/account", expectText: "Welcome", expectTitle: "Account", selector: "main", match: match
        )
        XCTAssertEqual(HumanHandoffParams(
            expectUrl: "/account", expectText: "Welcome", expectTitle: "Account", selector: "main", match: match
        ).predicate, predicate)
        for predicate in [
            HumanHandoffPredicate(expectUrl: "/account"),
            HumanHandoffPredicate(expectText: "Welcome"),
            HumanHandoffPredicate(expectTitle: "Account"),
            HumanHandoffPredicate(selector: "main"),
            HumanHandoffPredicate(match: match)
        ] {
            XCTAssertFalse(predicate.isEmpty)
        }
    }

    func testHumanHandoffTimingClamping() {
        let cases: [(Int?, Int)] = [
            (nil, 300_000), (Int.min, 300_000), (0, 300_000), (1, 5_000), (5_000, 5_000),
            (25_000, 25_000), (900_000, 900_000), (Int.max, 900_000)
        ]
        for (raw, expected) in cases {
            XCTAssertEqual(HumanHandoffTiming.clampedTimeoutMs(raw), expected)
        }
        XCTAssertEqual(HumanHandoffTiming.defaultTimeoutMs, 300_000)
        XCTAssertEqual(HumanHandoffTiming.minTimeoutMs, 5_000)
        XCTAssertEqual(HumanHandoffTiming.maxTimeoutMs, 900_000)
        XCTAssertEqual(HumanHandoffTiming.mcpWaitSliceMs, 45_000)
        XCTAssertEqual(HumanHandoffTiming.mcpSliceSocketMarginMs, 15_000)
        XCTAssertEqual(HumanHandoffTiming.terminalRetentionSeconds, 120)
        XCTAssertEqual(HumanHandoffTiming.maxActiveOperations, 32)
        XCTAssertEqual(HumanHandoffTiming.maxRetainedTerminalResults, 64)
        XCTAssertEqual(HumanHandoffTiming.predicatePollIntervalMs, 800)
        XCTAssertEqual(HumanHandoffTiming.taskHeartbeatSeconds, 30)
    }

    func testHumanHandoffStatusTerminalAndActiveFlags() {
        let terminal: [HumanHandoffStatus] = [.completed, .autoResumed, .cancelled, .timedOut]
        let active: [HumanHandoffStatus] = [.running, .waitingForHuman, .pending]
        XCTAssertEqual(Set(HumanHandoffStatus.allCases), Set(terminal + active))
        XCTAssertEqual(terminal.map(\.rawValue), ["completed", "auto_resumed", "cancelled", "timed_out"])
        XCTAssertEqual(active.map(\.rawValue), ["running", "waiting_for_human", "pending"])
        XCTAssertEqual(HumanHandoffAction.allCases.map(\.rawValue), ["start", "await", "status", "cancel"])
        for status in terminal {
            XCTAssertTrue(status.isTerminal)
            XCTAssertFalse(status.isActive)
        }
        for status in active {
            XCTAssertFalse(status.isTerminal)
            XCTAssertTrue(status.isActive)
        }
    }

    func testHumanHandoffResultAndPromptRoundTrip() throws {
        let snapshot = WindowSnapshot(
            app: AppDescriptor(pid: 42, name: "Chrome", bundleId: "com.google.Chrome", windowId: 99),
            timestampMs: 1_700_000_000_000,
            latencyMs: 12
        )
        let actionResult = BatchActionResult(
            success: true, totalLatencyMs: 12, stepResults: [], observation: snapshot
        )
        let result = HumanHandoffResult(
            handoffId: "handoff-1", status: .autoResumed, reason: "Confirm sign-in", title: "Sign in",
            target: "browser", appPid: 42, windowId: 99, browserProfile: "Work", browserTabId: 14,
            elapsedMs: 12_000, remainingMs: 18_000, matchedCondition: "expectUrl",
            userFocusedTarget: true, snapshot: snapshot, actionResult: actionResult,
            skillRun: SkillRunResult(name: "open_account", success: true, actionResult: actionResult),
            message: "Sign-in confirmed."
        )
        let target = HumanHandoffTargetIdentity(
            kind: .browser, appName: "Chrome", bundleId: "com.google.Chrome", pid: 42, windowId: 99,
            windowTitle: "Account", browserProfile: "Work", extensionInstanceId: "bridge-1",
            browserTabId: 14, browserUrl: "https://example.com/account", targetDisplayName: "Chrome · Account"
        )
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let prompt = HumanHandoffPrompt(
            id: result.handoffId, generation: 2, title: "Sign in", reason: result.reason, target: target,
            taskId: "task-1", agentName: "Agent", createdAt: now, deadline: now.addingTimeInterval(30),
            waitingBehind: 1, userTookOver: true, hasAutoResumePredicate: true
        )
        try assertRoundTrip(result)
        try assertRoundTrip(prompt)
        XCTAssertEqual(try jsonObject(from: result)["status"] as? String, "auto_resumed")
        XCTAssertEqual(try jsonObject(from: prompt)["id"] as? String, result.handoffId)
        let decodedTarget = try JSONDecoder().decode(
            HumanHandoffTargetIdentity.self, from: JSONEncoder().encode(target)
        )
        XCTAssertTrue(Set([target]).contains(decodedTarget))
    }

    func testBrowserEmulationSetsOnlyColorSchemeAndTouch() throws {
        XCTAssertEqual(BrowserEmulationParams(colorScheme: " Dark ").resolvedSpec(), .init(reset: false, colorScheme: .dark))
        XCTAssertEqual(BrowserEmulationParams(touch: true).resolvedSpec(), .init(reset: false, touch: true))
        XCTAssertEqual(BrowserEmulationParams(touch: false, colorScheme: "light").resolvedSpec(),
                       .init(reset: false, touch: false, colorScheme: .light))
        for colorScheme in [nil, " System "] {
            let reset = BrowserEmulationParams(preset: " Reset\n", colorScheme: colorScheme)
            XCTAssertTrue(reset.isResetOnly)
            XCTAssertEqual(reset.resolvedSpec(), .init(reset: true, colorScheme: .system))
        }
        XCTAssertFalse(BrowserEmulationParams(colorScheme: "dark").isResetOnly)
        try assertRoundTrip(BrowserEmulationParams(touch: true, colorScheme: "dark"))
        try assertRoundTrip(ResolvedBrowserEmulationSpec(reset: false, touch: true, colorScheme: .dark))
    }

    /// UseMac never changes a tab's viewport size: every viewport field and device preset is refused, not dropped.
    func testBrowserEmulationRefusesEveryViewportFieldAndDevicePreset() throws {
        let decoder = JSONDecoder()
        let viewportPayloads = [
            #"{"width":390,"height":844}"#, #"{"width":900}"#, #"{"height":900,"colorScheme":"dark"}"#,
            #"{"scale":2}"#, #"{"deviceScaleFactor":2.5}"#, #"{"mobile":false}"#,
            #"{"preset":"mobile"}"#, #"{"preset":" Tablet "}"#, #"{"preset":"desktop","colorScheme":"dark"}"#,
            #"{"preset":"reset","width":400}"#
        ]
        for json in viewportPayloads {
            let params = try decoder.decode(BrowserEmulationParams.self, from: Data(json.utf8))
            XCTAssertEqual(params.validationError(), BrowserEmulationParams.viewportLockedMessage, json)
            XCTAssertNil(params.resolvedSpec(), json)
            XCTAssertFalse(params.isEmpty, json)
            XCTAssertFalse(params.isResetOnly, json)
        }
        // Explicit nulls are not a viewport request.
        let nulls = try decoder.decode(BrowserEmulationParams.self,
                                       from: Data(#"{"width":null,"height":null,"colorScheme":"dark"}"#.utf8))
        XCTAssertNil(nulls.validationError())
        // Viewport fields are never re-encoded.
        let decoded = try decoder.decode(BrowserEmulationParams.self,
                                         from: Data(#"{"width":390,"height":844,"touch":true,"userAgent":"ignored"}"#.utf8))
        XCTAssertEqual(Set(try jsonObject(from: decoded).keys), ["touch"])
    }

    func testBrowserEmulationValidationRejectsInvalidInputs() {
        let empty = BrowserEmulationParams(preset: " ", colorScheme: "\n")
        XCTAssertTrue(BrowserEmulationParams().isEmpty)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertFalse(BrowserEmulationParams(touch: false).isEmpty)
        let invalid: [(BrowserEmulationParams, String)] = [
            (empty, "colorScheme, touch, or preset reset"),
            (.init(preset: "phone"), "preset must be reset"),
            (.init(preset: " ", colorScheme: "dark"), "preset must be reset"),
            (.init(colorScheme: "sepia"), "dark, light, system"),
            (.init(touch: true, colorScheme: " "), "dark, light, system"),
            (.init(preset: "reset", touch: false), "cannot be combined"),
            (.init(preset: "reset", colorScheme: "dark"), "cannot be combined")
        ]
        for (params, messageFragment) in invalid {
            XCTAssertTrue(params.validationError()?.contains(messageFragment) == true, "Expected \(messageFragment) for \(params)")
            XCTAssertNil(params.resolvedSpec())
        }
        XCTAssertFalse(BrowserEmulationParams(preset: "reset", touch: false).isResetOnly)
        XCTAssertFalse(BrowserEmulationParams(preset: "reset", colorScheme: "sepia").isResetOnly)
    }

    func testBrowserConsoleLevelNormalizationAndEntryRoundTrip() throws {
        let aliases: [(BrowserConsoleLevel, [String])] = [
            (.error, ["error", "assert", "exception"]),
            (.warn, ["warn", "warning"]),
            (.info, ["info"]),
            (.debug, ["debug", "verbose"]),
            (.log, ["log", "trace", "unknown", " Warning\n", ""])
        ]
        for (expected, names) in aliases {
            for name in names {
                XCTAssertEqual(BrowserConsoleLevel.normalize(name), expected)
            }
        }
        let entry = BrowserConsoleEntry(
            seq: 7, level: .error, source: "javascript", text: "Request failed",
            url: "https://example.com/script.js", line: 12, column: 4, stack: "load at script.js:12:4",
            timestampMs: 1_700_000_000_000, tabId: 14, documentId: 3,
            frameOrigin: "https://example.com", isOOPIF: true
        )
        try assertRoundTrip(entry)
        try assertRoundTrip(BrowserConsoleExtractPayload(entries: [entry], droppedCount: 4, repeatedCount: 2))
        let encoded = try jsonObject(from: entry)
        XCTAssertEqual(encoded["level"] as? String, "error")
        XCTAssertEqual(encoded["isOOPIF"] as? Bool, true)
    }

    func testSessionTraceSkillDraftAndChromeRecordedEventRoundTrip() throws {
        let url = "https://example.com/account"
        let timestamp: Int64 = 1_700_000_000_000
        let target = ResolvedSemanticTarget(
            selector: "input[type=password]", match: ElementMatch(title: "Password"),
            isSecureField: true, paramHint: "password"
        )
        let action = ActionStep(action: .setValue, selector: target.selector, text: "{{password}}")
        let trace = SessionTraceRecord(
            id: "trace-1", auditEntryId: "audit-1", taskId: "task-1", timestampMs: timestamp,
            method: "browserAct", targetKind: "browser", appName: "Chrome",
            appBundleId: "com.google.Chrome", browserProfile: "Work", url: url,
            steps: [
                SessionTraceStep(
                    step: action, resolvedTarget: target, redactedToParam: true,
                    suggestedParamName: "password", sourceUrl: url, isCoordinateOnly: false
                )
            ]
        )
        let warning = SkillValidationIssue(
            severity: .warning, stepIndex: 0, field: "text", message: "Requires a parameter."
        )
        let error = SkillValidationIssue(severity: .error, message: "Missing target.")
        let report = SkillValidationReport(issues: [warning], sensitiveSummaries: ["Password entry"])
        XCTAssertTrue(report.isValid)
        XCTAssertTrue(SkillValidationReport(issues: [], sensitiveSummaries: []).isValid)
        XCTAssertFalse(SkillValidationReport(issues: [warning, error], sensitiveSummaries: []).isValid)
        let draft = SkillDraft(
            name: "sign_in", description: "Enter a password", target: "browser", app: "Chrome",
            urlPattern: "https://example.com/*", steps: [action], autoParameterizedCount: 1,
            sourceLabel: "Recorder", validation: report
        )
        let event = ChromeRecordedEvent(
            recorderId: "recorder-1", generation: 2, seq: 7, tabId: 14, cdpSessionId: "session-1",
            frameId: "frame-1", documentId: 3, kind: .setValue, target: target, url: url,
            key: "Enter", modifiers: ["shift"], reason: "Field edited", timestampMs: timestamp
        )
        try assertRoundTrip(trace)
        try assertRoundTrip(draft)
        try assertRoundTrip(event)
        XCTAssertEqual(ChromeRecordedEventKind.allCases.map(\.rawValue), [
            "click", "doubleClick", "rightClick", "setValue", "select", "navigate", "pressKey", "humanStep"
        ])
        var incoming = try jsonObject(from: event)
        incoming["value"] = "untrusted field value"
        incoming["text"] = "untrusted field text"
        let data = try JSONSerialization.data(withJSONObject: incoming)
        let decoded = try JSONDecoder().decode(ChromeRecordedEvent.self, from: data)
        XCTAssertEqual(decoded, event)
        let reencoded = try jsonObject(from: decoded)
        XCTAssertEqual(Set(reencoded.keys), [
            "recorderId", "generation", "seq", "tabId", "cdpSessionId", "frameId", "documentId",
            "kind", "target", "url", "key", "modifiers", "reason", "timestampMs"
        ])
    }

    private func assertRoundTrip<T: Codable & Equatable>(
        _ value: T, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let data = try JSONEncoder().encode(value)
        XCTAssertEqual(try JSONDecoder().decode(T.self, from: data), value, file: file, line: line)
    }

    private func jsonObject<T: Encodable>(from value: T) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
