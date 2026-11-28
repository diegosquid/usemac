import Foundation
import UseMacProtocol

public enum SkillValidationMode: Sendable {
    case save, importDraft, runtimeExpanded
}

public enum SkillImportError: Error, LocalizedError, Equatable, Sendable {
    case fileTooLarge(maxBytes: Int)
    case invalidJSON(String)
    case tooManySkills(maxCount: Int)
    case emptyImport

    public var errorDescription: String? {
        switch self {
        case .fileTooLarge(let maxBytes): return "Skill import exceeds \(maxBytes) bytes."
        case .invalidJSON(let reason): return "Invalid skill JSON: \(reason)"
        case .tooManySkills(let maxCount): return "Import at most \(maxCount) skills at a time."
        case .emptyImport: return "The import does not contain any skills."
        }
    }
}

public enum SkillValidator {
    public static let maxImportBytes = 512_000
    public static let maxImportedSkills = 50
    public static let maxSteps = 100
    public static let maxFieldsPerForm = 50
    public static let maxStringLength = 8_000
    public static let maxTimeoutMs = 900_000
    public static let maxDurationMs = 60_000

    public static func isEphemeralElementRef(_ raw: String?) -> Bool {
        raw?.trimmingCharacters(in: .whitespacesAndNewlines)
            .range(of: #"\A@[ebv]\d+\z"#, options: .regularExpression) != nil
    }

    static func effectiveTarget(target: String?, steps: [ActionStep], urlPattern: String?, app: String?) -> String? {
        if let target { return target }
        if urlPattern != nil || steps.contains(where: { usesBrowserSelector($0) || $0.action == .openURL || $0.action == .navigate }) {
            return "browser"
        }
        if app != nil { return "native" }
        return nil
    }

    static func usesBrowserSelector(_ step: ActionStep) -> Bool {
        ([step.selector, step.toSelector, step.submitSelector] + (step.fields ?? []).map(\.selector))
            .contains { $0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
    }

    static func isCoordinateOnly(_ step: ActionStep) -> Bool {
        switch step.action {
        case .click, .doubleClick, .rightClick, .hover, .focus, .drag, .scroll, .scrollIntoView,
             .type, .setValue, .pressKey, .axAction, .fillForm, .uploadFile, .saveFile, .scrollUntil:
            let source = (step.x != nil || step.y != nil) && step.match?.isEmpty != false
                && step.selector?.isEmpty != false && step.menuPath?.isEmpty != false
            let destination = step.action == .drag && (step.toX != nil || step.toY != nil)
                && step.toMatch?.isEmpty != false && step.toSelector?.isEmpty != false
            return source || destination
        default:
            return false
        }
    }

    public static func validate(
        name: String,
        target: String?,
        steps: [ActionStep],
        urlPattern: String? = nil,
        app: String? = nil,
        mode: SkillValidationMode
    ) -> SkillValidationReport {
        var issues: [SkillValidationIssue] = []
        var summaries: [String] = []
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanName.isEmpty || cleanName.count > 120 {
            issues.append(.init(severity: .error, field: "name", message: "Use a skill name of 1 to 120 characters."))
        }
        if steps.isEmpty || steps.count > maxSteps {
            issues.append(.init(severity: .error, field: "steps", message: "Include 1 to \(maxSteps) action steps."))
        }
        if let target, target != "browser" && target != "native" {
            issues.append(.init(severity: .error, field: "target", message: "Target must be browser or native."))
        }
        for (field, value) in [("urlPattern", urlPattern), ("app", app)] where isOverlong(value) {
            issues.append(.init(severity: .error, field: field, message: stringLimitMessage))
        }

        let effective = effectiveTarget(target: target, steps: steps, urlPattern: urlPattern, app: app)
        for (index, step) in steps.prefix(maxSteps).enumerated() {
            func error(_ field: String, _ message: String) {
                issues.append(.init(severity: .error, stepIndex: index, field: field, message: message))
            }

            if effective == "browser", [.menuAction, .saveFile, .axAction].contains(step.action) {
                error("action", "\(step.action.rawValue) requires a native skill.")
            }
            if effective == "native", usesBrowserSelector(step) {
                error("selector", "CSS selectors require a browser skill.")
            }
            if isCoordinateOnly(step) {
                issues.append(.init(severity: .warning, stepIndex: index, field: "coordinates",
                                    message: "Coordinate-only targets can change when the window or layout moves."))
            }
            if (step.timeoutMs ?? 0) > maxTimeoutMs {
                error("timeoutMs", "Timeout must not exceed \(maxTimeoutMs) ms.")
            }
            if (step.durationMs ?? 0) > maxDurationMs {
                error("durationMs", "Duration must not exceed \(maxDurationMs) ms.")
            }
            if (step.fields?.count ?? 0) > maxFieldsPerForm {
                error("fields", "Use at most \(maxFieldsPerForm) fields per form.")
            }

            var references = [("elementId", step.elementId), ("toElementId", step.toElementId)]
            var strings = stepStrings(step)
            for (fieldIndex, field) in (step.fields ?? []).prefix(maxFieldsPerForm).enumerated() {
                let prefix = "fields[\(fieldIndex)]"
                references.append(("\(prefix).elementId", field.elementId))
                strings += [("\(prefix).selector", field.selector), ("\(prefix).label", field.label),
                            ("\(prefix).value", field.value)]
                strings += matchStrings(field.match, prefix: "\(prefix).match")
            }
            for (field, value) in references where isEphemeralElementRef(value) {
                error(field, "Snapshot element IDs cannot be replayed. Use a semantic target instead.")
            }
            for (field, value) in strings + references where isOverlong(value) {
                error(field, stringLimitMessage)
            }

            switch step.action {
            case .openURL, .navigate:
                let address = step.url ?? step.text
                if let address, !isOverlong(address), !permitsNavigation(address, mode: mode) {
                    error(step.url == nil ? "text" : "url", "Navigation must use an HTTP(S) URL, about:blank, or a URL without a scheme.")
                }
                let host = address.flatMap { sanitizedHost($0) }
                summaries.append(host.map { "Navigate to \($0)" } ?? "Navigate to a URL")
            case .pressKey:
                let shortcutModifiers: Set<String> = ["cmd", "command", "meta", "ctrl", "control"]
                if (step.modifiers ?? []).contains(where: { shortcutModifiers.contains($0.lowercased()) }) {
                    summaries.append("Press a Command or Control shortcut")
                }
            case .uploadFile:
                summaries.append("Upload local files")
            case .saveFile:
                summaries.append("Save a local file")
            default:
                break
            }
        }
        return SkillValidationReport(issues: issues, sensitiveSummaries: summaries)
    }

    public static func decodeImportDrafts(from data: Data) -> Result<[SkillDraft], SkillImportError> {
        guard data.count <= maxImportBytes else { return .failure(.fileTooLarge(maxBytes: maxImportBytes)) }
        do {
            let json = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            let decoder = JSONDecoder()
            let records: [SkillRecord]
            if let array = json as? [Any] {
                guard !array.isEmpty else { return .failure(.emptyImport) }
                guard array.count <= maxImportedSkills else { return .failure(.tooManySkills(maxCount: maxImportedSkills)) }
                records = try decoder.decode([SkillRecord].self, from: data)
            } else {
                records = [try decoder.decode(SkillRecord.self, from: data)]
            }
            return .success(records.map { record in
                let target = record.target == "browser" || record.target == "native" ? record.target : nil
                return SkillDraft(
                    name: record.name,
                    description: record.description ?? "",
                    target: effectiveTarget(target: target, steps: record.steps, urlPattern: record.urlPattern, app: record.app) ?? "native",
                    app: record.app,
                    urlPattern: record.urlPattern,
                    steps: record.steps,
                    autoParameterizedCount: 0,
                    sourceLabel: "Imported file",
                    validation: validate(record, mode: .importDraft)
                )
            })
        } catch {
            return .failure(.invalidJSON("Expected a skill object or an array of skill objects with valid fields."))
        }
    }

    static func validate(_ record: SkillRecord, mode: SkillValidationMode) -> SkillValidationReport {
        var report = validate(name: record.name, target: record.target, steps: record.steps,
                              urlPattern: record.urlPattern, app: record.app, mode: mode)
        for (field, values) in [("description", [record.description ?? ""]), ("params", record.params ?? [])]
            where values.contains(where: { isOverlong($0) }) {
            report.issues.append(.init(severity: .error, field: field, message: stringLimitMessage))
        }
        return report
    }

    static func permitsNavigation(_ raw: String, mode: SkillValidationMode) -> Bool {
        // Browser URL parsers remove tabs and line breaks even inside the scheme.
        let compact = raw.replacingOccurrences(of: "[\\t\\r\\n]", with: "", options: .regularExpression)
        let address = compact.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        let lower = address.lowercased()
        if lower == "about:blank" || lower.hasPrefix("https://") || lower.hasPrefix("http://") { return true }
        if mode != .runtimeExpanded {
            // Remove templates before checking the fixed scheme. The expansion is checked separately.
            let withoutParams = address.replacingOccurrences(of: #"\{\{[^{}]+\}\}"#, with: "", options: .regularExpression)
            return !hasScheme(withoutParams)
        }
        return !hasScheme(address)
    }

    private static func hasScheme(_ address: String) -> Bool {
        address.range(of: #"\A[a-zA-Z][a-zA-Z0-9+.\-]*:"#, options: .regularExpression) != nil
    }

    static func sanitizedHost(_ raw: String) -> String? {
        guard !isOverlong(raw), permitsNavigation(raw, mode: .runtimeExpanded) else { return nil }
        let clean = AuditRedactor.redactURL(raw)
        let components = URLComponents(string: clean)
        let host = components?.scheme == nil
            ? (components?.host ?? URLComponents(string: "https://" + clean)?.host)
            : components?.host
        guard let host, !host.isEmpty, !host.contains("{"), !host.contains("}"),
              AuditRedactor.scrubSensitivePatterns(in: host) == host else { return nil }
        return host
    }

    private static var stringLimitMessage: String { "Text must not exceed \(maxStringLength) characters." }

    private static func isOverlong(_ value: String?) -> Bool {
        (value?.count ?? 0) > maxStringLength
    }

    private static func stepStrings(_ step: ActionStep) -> [(String, String?)] {
        var values: [(String, String?)] = [
            ("app", step.app), ("selector", step.selector), ("text", step.text), ("key", step.key),
            ("url", step.url), ("actionName", step.actionName), ("submitSelector", step.submitSelector),
            ("expectText", step.expectText), ("expectNotText", step.expectNotText), ("expectUrl", step.expectUrl),
            ("expectTitle", step.expectTitle), ("toSelector", step.toSelector)
        ]
        for (name, items) in [("files", step.files), ("modifiers", step.modifiers), ("menuPath", step.menuPath)] {
            values += (items ?? []).map { (name, $0) }
        }
        values += matchStrings(step.match, prefix: "match")
        values += matchStrings(step.toMatch, prefix: "toMatch")
        values += matchStrings(step.submitMatch, prefix: "submitMatch")
        return values
    }

    private static func matchStrings(_ match: ElementMatch?, prefix: String) -> [(String, String?)] {
        guard let match else { return [] }
        return [("\(prefix).role", match.role), ("\(prefix).title", match.title),
                ("\(prefix).value", match.value), ("\(prefix).text", match.text)]
    }
}
