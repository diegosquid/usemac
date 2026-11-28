import Foundation
import XCTest
@testable import UseMacEngine
@testable import UseMacProtocol

final class SkillTraceAndValidatorTests: XCTestCase {
    private var directory: URL!
    private var traceStore: SessionTraceStore!
    private var priorRecordTypedText = false

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("usemac-trace-\(UUID())")
        traceStore = SessionTraceStore(directory: directory)
        priorRecordTypedText = AuditLogSettings.recordsTypedText
        AuditLogSettings.recordsTypedText = false
    }

    override func tearDown() {
        traceStore.flush()
        try? FileManager.default.removeItem(at: directory)
        AuditLogSettings.recordsTypedText = priorRecordTypedText
        super.tearDown()
    }

    func testSessionTraceNeverWritesPlaintextWhenRecordTypedTextIsOff() throws {
        let typed = "private draft of the message"
        let oldValue = "previous editor contents"
        let fieldInput = "private street address"
        let record = makeTrace(steps: [
            raw(.init(action: .type, elementId: "@e1", text: typed, match: .init(value: oldValue)),
                target: .init(match: .init(role: "AXTextField", title: "Message", value: oldValue),
                              paramHint: "Message body")),
            raw(.init(action: .fillForm, fields: [.init(elementId: "@b9", selector: "#street", label: "Street", value: fieldInput)])),
            raw(.init(action: .assert, expectText: "Result: \(typed)")),
            raw(.init(action: .pressKey, key: "z")),
            raw(.init(action: .type, text: "{{actually_typed_literally}}"))
        ])
        traceStore.append(record)
        traceStore.flush()

        let disk = try String(contentsOf: traceFile(), encoding: .utf8)
        for forbidden in [typed, oldValue, fieldInput, "@e1", "@b9", #""key":"z""#, "actually_typed_literally"] {
            XCTAssertFalse(disk.contains(forbidden), forbidden)
        }
        let safe = try XCTUnwrap(traceStore.records(forAuditEntryIds: [record.auditEntryId], taskId: nil).first)
        XCTAssertEqual(safe.steps[0].step.text, "{{message_body}}")
        XCTAssertEqual(safe.steps[0].step.match?.title, "Message")
        XCTAssertNil(safe.steps[0].resolvedTarget?.match?.value)
        XCTAssertEqual(safe.steps[1].step.fields?.first?.value, "{{street}}")
        XCTAssertEqual(safe.steps[2].step.expectText, "Result: [redacted]")
        XCTAssertEqual(safe.steps[3].step.action, .type)
        XCTAssertTrue(safe.steps[3].redactedToParam)
    }

    func testSessionTraceRedactsSensitivePatternsAndSecureFieldsEvenWhenRecordTypedTextIsOn() throws {
        AuditLogSettings.recordsTypedText = true
        let record = makeTrace(steps: [
            raw(.init(action: .type, text: "hello world")),
            raw(.init(action: .setValue, text: "shortvalue", match: .init(value: "value-from-ax")),
                target: .init(isSecureField: true, paramHint: "Login field")),
            raw(.init(action: .type, text: "{{ghp_0123456789abcdefghij}}")),
            raw(.init(action: .fillForm, fields: [
                .init(label: "PIN", value: "7391"), .init(label: "Card CVV", value: "987")
            ])),
            raw(.init(action: .navigate, text: "https://name:password@example.test/?access_token=privatequery",
                      expectUrl: "https://example.test/?password=otherquery"))
        ])
        traceStore.append(record)
        traceStore.flush()

        let disk = try String(contentsOf: traceFile(), encoding: .utf8)
        XCTAssertTrue(disk.contains("hello world"))
        for forbidden in ["shortvalue", "value-from-ax", "ghp_0123456789abcdefghij", #""value":"7391""#, #""value":"987""#,
                          "name:password", "privatequery", "otherquery"] {
            XCTAssertFalse(disk.contains(forbidden), forbidden)
        }
        let safe = try XCTUnwrap(traceStore.records(forAuditEntryIds: [record.auditEntryId], taskId: nil).first)
        XCTAssertEqual(safe.steps[1].step.text, "{{login_field}}")
        XCTAssertEqual(safe.steps[3].step.fields?.map(\.value), ["{{pin}}", "{{card_cvv}}"])
        XCTAssertNil(safe.steps[1].step.match?.value)
    }

    func testSessionTraceJoinsAdHocSessionByAuditEntryId() throws {
        let newest = auditEntry(at: 3_000)
        let older = auditEntry(at: 2_000)
        let session = try XCTUnwrap(AuditLogSessionGrouper.group([newest, older]).first)
        XCTAssertNil(session.taskId)
        XCTAssertEqual(session.id, "adhoc:\(older.id)")
        XCTAssertEqual(session.entryIds, [newest.id, older.id])

        let later = makeTrace(auditId: newest.id, timestamp: 3_000)
        let earlier = makeTrace(auditId: older.id, timestamp: 2_000)
        let separate = makeTrace(taskId: "explicit", timestamp: 1_000)
        [later, separate, earlier].forEach(traceStore.append)
        XCTAssertTrue(traceStore.hasTrace(forAuditEntryIds: session.entryIds, taskId: nil))
        XCTAssertFalse(traceStore.hasTrace(forAuditEntryIds: ["missing"], taskId: nil))
        XCTAssertEqual(traceStore.records(forAuditEntryIds: session.entryIds, taskId: nil), [earlier, later])
        XCTAssertEqual(traceStore.records(forAuditEntryIds: session.entryIds, taskId: "explicit"), [separate, earlier, later])
    }

    func testSessionTraceClearAllBumpsDeletionGenerationAndPreventsResurrection() throws {
        let old = makeTrace(steps: [raw(.init(action: .type, text: "discarded input"))])
        let generation = traceStore.deletionGeneration
        for _ in 0..<80 { traceStore.append(old) }
        traceStore.clearAll()
        XCTAssertEqual(traceStore.deletionGeneration, generation + 1)
        XCTAssertFalse(traceStore.hasTrace(forAuditEntryIds: [old.auditEntryId], taskId: nil))

        let fresh = makeTrace()
        traceStore.append(fresh)
        traceStore.flush()
        let reopened = SessionTraceStore(directory: directory)
        XCTAssertEqual(reopened.records(forAuditEntryIds: [old.auditEntryId, fresh.auditEntryId], taskId: nil), [fresh])
    }

    func testSessionTraceEnforcesPrivatePosixPermissions() throws {
        let record = makeTrace()
        traceStore.append(record)
        traceStore.flush()
        let file = try traceFile()
        let manager = FileManager.default
        XCTAssertEqual(try manager.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)

        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        traceStore.append(record)
        traceStore.flush()
        XCTAssertEqual(try manager.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(traceStore.records(forAuditEntryIds: [record.auditEntryId], taskId: nil).count, 2)
    }

    func testAuditClearAndRetentionNotifyTraceStoreWithoutExposingTraceInExports() throws {
        let audit = AuditLogStore(directory: directory.appendingPathComponent("audit"), retentionDays: { 7 })
        let trace = try XCTUnwrap(traceStore)
        let now = Date()
        audit.onRetentionOrClear = { days, cleared in
            if cleared { trace.clearAll() }
            else if let days { trace.prune(retentionDays: days, now: now) }
        }
        let recent = auditEntry(at: Int64(now.timeIntervalSince1970 * 1_000))
        let old = auditEntry(at: recent.timestampMs - 10 * 86_400_000)
        audit.append(recent)
        audit.append(old)
        trace.append(makeTrace(auditId: recent.id, timestamp: recent.timestampMs,
                               steps: [raw(.init(action: .click, selector: "#local-only-target"))]))
        trace.append(makeTrace(auditId: old.id, timestamp: old.timestampMs))

        audit.prune(now: now)
        XCTAssertEqual(audit.entries(matching: .init(limit: nil)), [recent])
        XCTAssertEqual(trace.records(forAuditEntryIds: [recent.id, old.id], taskId: nil).map(\.auditEntryId), [recent.id])
        let exported = AuditLogStore.export(audit.entries(matching: .init()), as: .jsonl)
        XCTAssertFalse(String(decoding: exported, as: UTF8.self).contains("local-only-target"))

        audit.clearAll()
        XCTAssertEqual(audit.deletionGeneration, 1)
        XCTAssertEqual(trace.deletionGeneration, 1)
        XCTAssertTrue(audit.entries(matching: .init()).isEmpty)
        XCTAssertFalse(trace.hasTrace(forAuditEntryIds: [recent.id, old.id], taskId: nil))
    }

    func testSkillValidatorRejectsEphemeralRefsInTargetsButAllowsLiteralTextMentioningAtE1() {
        let steps: [ActionStep] = [
            .init(action: .drag, elementId: " @e1 ", toElementId: "@b2"),
            .init(action: .fillForm, fields: [.init(elementId: "@v3", value: "@e1")]),
            .init(action: .type, text: "Mention @e1 literally"),
            .init(action: .assert, expectText: "@b1")
        ]
        for mode in [SkillValidationMode.save, .importDraft, .runtimeExpanded] {
            let report = SkillValidator.validate(name: "refs", target: nil, steps: steps, mode: mode)
            XCTAssertEqual(report.issues.map(\.field), ["elementId", "toElementId", "fields[0].elementId"])
            XCTAssertTrue(SkillValidator.validate(name: "literal", target: nil,
                                                  steps: Array(steps.suffix(2)), mode: mode).isValid)
        }
        XCTAssertFalse(SkillValidator.isEphemeralElementRef("#ref-@e1"))
    }

    func testSkillValidatorRejectsMixedTargetAndCrossTargetStepsAndEnforcesBounds() {
        XCTAssertFalse(validate(target: "mixed", [.init(action: .wait)]).isValid)
        XCTAssertFalse(validate(target: "Browser", [.init(action: .wait)]).isValid)
        XCTAssertFalse(validate(target: "browser", [
            .init(action: .menuAction), .init(action: .saveFile), .init(action: .axAction)
        ]).isValid)
        XCTAssertFalse(validate(target: nil, [.init(action: .click, selector: "#x"), .init(action: .menuAction)]).isValid)
        XCTAssertFalse(validate(target: "native", [.init(action: .fillForm, fields: [.init(selector: "input")])]).isValid)
        XCTAssertFalse(validate(target: "native", [.init(action: .drag, toSelector: "#drop")]).isValid)
        XCTAssertFalse(validate(target: nil, Array(repeating: .init(action: .wait), count: SkillValidator.maxSteps + 1)).isValid)

        let bounds = validate(target: nil, [
            .init(action: .wait, durationMs: SkillValidator.maxDurationMs + 1, timeoutMs: SkillValidator.maxTimeoutMs + 1),
            .init(action: .fillForm, fields: Array(repeating: .init(label: "Name"), count: SkillValidator.maxFieldsPerForm + 1)),
            .init(action: .assert, submitMatch: .init(title: String(repeating: "a", count: SkillValidator.maxStringLength + 1))),
            .init(action: .click, x: 20, y: 30)
        ])
        XCTAssertEqual(bounds.issues.compactMap(\.field), ["timeoutMs", "durationMs", "fields", "submitMatch.title", "coordinates"])
        XCTAssertEqual(bounds.issues.last?.severity, .warning)
    }

    func testSkillValidatorRuntimeExpandedRejectsBlockedUrlSchemes() throws {
        let skill = SkillRecord(name: "navigate", target: "browser", steps: [.init(action: .navigate, url: "{{address}}")])
        XCTAssertTrue(validate(target: "browser", skill.steps).isValid)
        for url in ["file:///private/item", "JavAsCript:example", " \rja\tvascript:example",
                    "chrome://settings", "data:text/plain,example", "about:config", "https:example.test"] {
            XCTAssertThrowsError(try SkillStore.expandedSteps(for: skill, with: ["address": url]), url)
        }
        for url in ["http://example.test", "https://example.test", "about:blank", "example.test/area", "//example.test"] {
            XCTAssertEqual(try SkillStore.expandedSteps(for: skill, with: ["address": url]).first?.url, url)
        }
        XCTAssertFalse(validate(target: "browser", [.init(action: .openURL, url: "file://{{path}}")]).isValid)
        XCTAssertTrue(validate(target: "browser", [.init(action: .openURL, url: "https://{{host}}/{{path}}")]).isValid)
        XCTAssertFalse(SkillValidator.validate(name: "fallback", target: "browser",
                                               steps: [.init(action: .openURL, text: "data:text/plain,x")],
                                               mode: .runtimeExpanded).isValid)
    }

    func testSkillStoreEnforcesValidationOnBothSaveOverloadsAndPreservesValidRecordsOnCorruptEntry() throws {
        let url = directory.appendingPathComponent("skills.json")
        let store = SkillStore(storageURL: url)
        let usedByBoth = [ActionStep(action: .click, elementId: "@e1")]
        for save in [
            { try store.save(SkillSaveParams(name: "bad-params", steps: usedByBoth)) },
            { try store.save(SkillRecord(name: "bad-record", steps: usedByBoth)) }
        ] {
            XCTAssertThrowsError(try save()) { error in
                guard case .validationFailed(let issues) = error as? SkillStoreError else {
                    return XCTFail("Unexpected error: \(error)")
                }
                XCTAssertEqual(issues.first?.field, "elementId")
            }
        }
        XCTAssertThrowsError(try store.save(SkillRecord(name: "", steps: []))) { error in
            guard case .validationFailed(let issues) = error as? SkillStoreError else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(issues.compactMap(\.field), ["name", "steps"])
        }
        let good = try store.save(SkillSaveParams(name: "good", steps: [.init(action: .wait, durationMs: 10)]))
        let another = try store.save(SkillRecord(name: "another", steps: [.init(action: .type, text: "@e1")]))
        let existing = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [Any])
        let bad = ["name": "corrupt", "steps": "not an array"]
        let array = [existing[0], bad, existing[1]]
        try JSONSerialization.data(withJSONObject: array).write(to: url)
        let reopened = SkillStore(storageURL: url)
        XCTAssertEqual(reopened.list(), [another, good])
        XCTAssertEqual(reopened.corruptedRecordCount, 1)
        XCTAssertTrue(reopened.validationReport(for: good).isValid)
    }

    func testSkillImportProducesInertDraftWithSensitivePreviewAndStripsRunHistory() throws {
        let record = SkillRecord(name: "Operations", target: "browser", steps: [
            .init(action: .openURL, url: "https://alice:privatepass@example.test/path?token=secretvalue"),
            .init(action: .pressKey, key: "k", modifiers: ["meta"]),
            .init(action: .uploadFile, files: ["/private/file.txt"])
        ], runCount: 83, lastSuccessAtMs: 12_345)
        let data = try JSONEncoder().encode(record)
        let drafts = try SkillValidator.decodeImportDrafts(from: data).get()
        let draft = try XCTUnwrap(drafts.first)
        XCTAssertEqual(draft.sourceLabel, "Imported file")
        XCTAssertEqual(draft.steps, record.steps)
        XCTAssertTrue(draft.validation.isValid)
        XCTAssertEqual(draft.validation.sensitiveSummaries, [
            "Navigate to example.test", "Press a Command or Control shortcut", "Upload local files"
        ])
        let draftJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(draft)) as? [String: Any])
        XCTAssertNil(draftJSON["runCount"])
        XCTAssertNil(draftJSON["lastSuccessAtMs"])

        let store = SkillStore(storageURL: directory.appendingPathComponent("skills.json"))
        XCTAssertTrue(store.list().isEmpty)
        let exported = try store.exportJSON(records: [record])
        let exportedRecord = try XCTUnwrap(JSONDecoder().decode([SkillRecord].self, from: exported).first)
        XCTAssertEqual(exportedRecord.runCount, 0)
        XCTAssertNil(exportedRecord.lastSuccessAtMs)
        XCTAssertEqual(try SkillValidator.decodeImportDrafts(from: exported).get(), drafts)
    }

    func testSkillImportRejectsOversizeInputsAndReportsUnsafeDrafts() throws {
        XCTAssertEqual(SkillValidator.decodeImportDrafts(from: Data(repeating: 0, count: SkillValidator.maxImportBytes + 1)),
                       .failure(.fileTooLarge(maxBytes: SkillValidator.maxImportBytes)))
        XCTAssertEqual(SkillValidator.decodeImportDrafts(from: Data("[]".utf8)), .failure(.emptyImport))
        let record = SkillRecord(name: "invalid", target: "mixed", steps: [.init(action: .click, elementId: "@v5")])
        let tooMany = try JSONEncoder().encode(Array(repeating: record, count: SkillValidator.maxImportedSkills + 1))
        XCTAssertEqual(SkillValidator.decodeImportDrafts(from: tooMany), .failure(.tooManySkills(maxCount: SkillValidator.maxImportedSkills)))
        let draft = try XCTUnwrap(SkillValidator.decodeImportDrafts(from: JSONEncoder().encode(record)).get().first)
        XCTAssertEqual(draft.target, "native")
        XCTAssertFalse(draft.validation.isValid)
        guard case .failure(.invalidJSON) = SkillValidator.decodeImportDrafts(from: Data("{not-json".utf8)) else {
            return XCTFail("Expected an invalid JSON error")
        }
    }

    func testSkillDraftBuilderFromSessionReturnsNilWithoutTracesAndBuildsCleanDraftWithTraces() throws {
        let action = auditEntry(at: 2_000)
        let observation = auditEntry(at: 3_000, method: "browser_observe")
        let session = try XCTUnwrap(AuditLogSessionGrouper.group([observation, action]).first)
        XCTAssertNil(SkillDraftBuilder.fromSession(session, traces: []))
        let inputTarget = ResolvedSemanticTarget(selector: "#query", paramHint: "Search term")
        let trace = makeTrace(auditId: action.id, timestamp: action.timestampMs, kind: "browser",
                              url: "https://example.test/search?token=ignore", steps: [
            raw(.init(action: .setValue, elementId: "@b1", text: "one"), target: inputTarget),
            raw(.init(action: .setValue, elementId: "@b1", text: "two"), target: inputTarget)
        ])
        let read = makeTrace(auditId: observation.id, timestamp: observation.timestampMs, kind: "browser",
                             steps: [raw(.init(action: .assert, expectText: "observation"))])
        let draft = try XCTUnwrap(SkillDraftBuilder.fromSession(session, traces: [read, trace], suggestedName: " Run a Search! "))
        XCTAssertTrue(draft.validation.isValid, "\(draft.validation.issues)")
        XCTAssertEqual(draft.name, "run-a-search")
        XCTAssertEqual(draft.target, "browser")
        XCTAssertEqual(draft.urlPattern, "https://example.test/*")
        XCTAssertEqual(draft.steps.map(\.selector), ["#query", "#query"])
        XCTAssertEqual(draft.steps.map(\.text), ["{{search_term}}", "{{search_term_2}}"])
        XCTAssertEqual(draft.autoParameterizedCount, 2)
    }

    func testSkillDraftBuilderFromRecordedEventsNeverEmitsLiteralValuesAndSupportsHumanStepHook() throws {
        let target = ResolvedSemanticTarget(selector: "#query",
                                            match: .init(title: "Search", value: "uncaptured user value", text: "user text"),
                                            paramHint: "Search")
        let events: [ChromeRecordedEvent] = [
            recorded(.navigate, 1, url: "https://example.test/start?token=invisible"),
            recorded(.setValue, 2, target: target),
            recorded(.select, 3, target: target),
            recorded(.click, 4, target: target),
            recorded(.doubleClick, 5, target: target),
            recorded(.rightClick, 6, target: target),
            recorded(.pressKey, 7, key: "Return", modifiers: ["shift"]),
            recorded(.humanStep, 8, reason: "Confirm the preview"),
            recorded(.navigate, 9, url: "https://example.test/next")
        ]
        var reason: String?
        let draft = SkillDraftBuilder.fromRecordedEvents(events.reversed(), suggestedName: "From Chrome") {
            reason = $0
            return .init(action: .wait, durationMs: 15)
        }
        XCTAssertEqual(reason, "Confirm the preview")
        XCTAssertEqual(draft.steps.map(\.action), [.openURL, .setValue, .setValue, .click, .doubleClick, .rightClick, .pressKey, .wait, .navigate])
        XCTAssertEqual(draft.steps.compactMap(\.text), ["{{search}}", "{{search_2}}"])
        XCTAssertEqual(draft.steps[6].key, "Return")
        XCTAssertEqual(draft.steps[6].modifiers, ["shift"])
        XCTAssertEqual(draft.autoParameterizedCount, 2)
        XCTAssertEqual(draft.name, "from-chrome")
        XCTAssertEqual(draft.urlPattern, "https://example.test/*")
        XCTAssertTrue(draft.steps.allSatisfy { $0.match?.value == nil && $0.match?.text == nil })
        let json = try JSONEncoder().encode(draft)
        for forbidden in ["invisible", "uncaptured user value", "user text"] {
            XCTAssertFalse(String(decoding: json, as: UTF8.self).contains(forbidden))
        }
        XCTAssertTrue(draft.validation.isValid, "\(draft.validation.issues)")
        XCTAssertEqual(SkillDraftBuilder.fromRecordedEvents(events).steps.count, events.count - 1)
    }

    private func traceFile() throws -> URL {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix("trace-") })
    }

    private func makeTrace(auditId: String = UUID().uuidString, taskId: String? = nil,
                           timestamp: Int64 = 1_000, kind: String = "native", url: String? = nil,
                           steps: [SessionTraceStep] = []) -> SessionTraceRecord {
        SessionTraceRecord(id: UUID().uuidString, auditEntryId: auditId, taskId: taskId,
                           timestampMs: timestamp, method: "act", targetKind: kind, url: url, steps: steps)
    }

    private func raw(_ step: ActionStep, target: ResolvedSemanticTarget? = nil) -> SessionTraceStep {
        .init(step: step, resolvedTarget: target, redactedToParam: false, isCoordinateOnly: false)
    }

    private func auditEntry(at timestamp: Int64, method: String = "act") -> AuditEntry {
        .init(timestampMs: timestamp, method: method, targetApp: "Notes", summary: "No executable summary",
              latencyMs: 1, success: true)
    }

    private func validate(target: String?, _ steps: [ActionStep]) -> SkillValidationReport {
        SkillValidator.validate(name: "test", target: target, steps: steps, mode: .save)
    }

    private func recorded(_ kind: ChromeRecordedEventKind, _ seq: Int, target: ResolvedSemanticTarget? = nil,
                          url: String? = nil, key: String? = nil, modifiers: [String]? = nil,
                          reason: String? = nil) -> ChromeRecordedEvent {
        .init(recorderId: "recorder", generation: 1, seq: seq, tabId: 1, kind: kind, target: target,
              url: url, key: key, modifiers: modifiers, reason: reason, timestampMs: Int64(seq))
    }
}
