import Foundation
import UseMacProtocol

public enum SkillDraftBuilder {
    public static func fromSession(
        _ session: AuditSession,
        traces: [SessionTraceRecord],
        suggestedName: String? = nil
    ) -> SkillDraft? {
        guard !traces.isEmpty else { return nil }
        let records = traces.sorted { $0.timestampMs < $1.timestampMs }
        let observations = Set(session.entries.filter { AuditEntryKind($0) == .observation }.map(\.id))
        let recordText = AuditLogSettings.recordsTypedText
        var actions: [(record: SessionTraceRecord, trace: SessionTraceStep)] = []
        for record in records where !observations.contains(record.auditEntryId) {
            var resolved = record
            resolved.steps = record.steps.map { original in
                var trace = original
                trace.step.selector = trace.resolvedTarget?.selector ?? trace.step.selector
                trace.step.match = trace.resolvedTarget?.match ?? trace.step.match
                return trace
            }
            let safe = SessionTraceStore.sanitizeRecord(resolved, recordText: recordText)
            actions += safe.steps.map { (safe, $0) }
        }

        let browserCount = actions.count { kind(of: $0.record) == "browser" }
        let nativeCount = actions.count - browserCount
        let target = browserCount > nativeCount
            || (browserCount == nativeCount && records.first.map(kind(of:)) == "browser") ? "browser" : "native"

        let draftApp: String?
        let urlPattern: String?
        if target == "browser" {
            draftApp = nil
            urlPattern = actions.lazy.filter { kind(of: $0.record) == "browser" }.compactMap {
                pattern(for: $0.trace.step.url) ?? pattern(for: $0.trace.sourceUrl) ?? pattern(for: $0.record.url)
            }.first ?? records.lazy.filter { kind(of: $0) == "browser" }.compactMap { pattern(for: $0.url) }.first
        } else {
            draftApp = actions.lazy.filter { kind(of: $0.record) == "native" }.compactMap {
                $0.record.appBundleId ?? $0.record.appName ?? $0.trace.step.app
            }.first ?? session.primaryApp
            urlPattern = nil
        }

        var names = ParameterNames(reserved: Set(SkillStore.extractParamNames(from: actions
            .filter { !$0.trace.redactedToParam }.map { $0.trace.step })))
        let steps = actions.map { _, trace in
            guard trace.redactedToParam else { return trace.step }
            var step = trace.step
            if step.action == .type || step.action == .setValue {
                step.text = names.uniquify(step.text)
            }
            if step.action == .fillForm, let fields = step.fields {
                step.fields = fields.map { field in
                    var field = field
                    field.value = names.uniquify(field.value)
                    return field
                }
            }
            return step
        }
        let name = slug(suggestedName ?? session.title, fallback: "history-skill")
        var validation = SkillValidator.validate(name: name, target: target, steps: steps, urlPattern: urlPattern,
                                                 app: draftApp, mode: .save)
        if browserCount > 0 && nativeCount > 0 {
            validation.issues.append(.init(severity: .warning, field: "target",
                                           message: "This session includes browser and native actions. Selected \(target) as the primary target; review the steps before saving."))
        }
        return SkillDraft(name: name, description: "", target: target, app: draftApp, urlPattern: urlPattern,
                          steps: steps, autoParameterizedCount: names.count, sourceLabel: "History session",
                          validation: validation)
    }

    public static func fromRecordedEvents(
        _ events: [ChromeRecordedEvent],
        suggestedName: String? = nil,
        makeHumanStep: ((String) -> ActionStep?)? = nil
    ) -> SkillDraft {
        var steps: [ActionStep] = []
        var issues: [SkillValidationIssue] = []
        var names = ParameterNames()
        var paramIndex = 0
        var didNavigate = false
        var urlPattern: String?

        for event in events.sorted(by: { $0.seq < $1.seq }) {
            urlPattern = urlPattern ?? pattern(for: event.url)
            let selector = event.target?.selector.map(AuditRedactor.sanitizeConsoleText)
            var match = event.target?.match
            match?.value = nil
            match?.text = nil // Can be derived from the field's contents.
            if let title = match?.title { match?.title = AuditRedactor.sanitizeConsoleText(title) }
            if let role = match?.role { match?.role = AuditRedactor.sanitizeConsoleText(role) }
            if match?.isEmpty == true { match = nil }
            switch event.kind {
            case .click, .doubleClick, .rightClick, .setValue, .select:
                if selector?.isEmpty != false && match == nil {
                    issues.append(.init(severity: .error, stepIndex: steps.count, field: "target",
                                        message: "A recorded interaction has no reusable target."))
                }
                switch event.kind {
                case .setValue, .select:
                    let hint = [event.target?.paramHint, match?.title, selector].map { $0.map(AuditRedactor.sanitizeConsoleText) }
                    let base = SessionTraceStore.parameterName(hints: hint, index: &paramIndex)
                    steps.append(ActionStep(action: .setValue, selector: selector, text: names.allocate(base), match: match))
                case .click:
                    steps.append(ActionStep(action: .click, selector: selector, match: match))
                case .doubleClick:
                    steps.append(ActionStep(action: .doubleClick, selector: selector, match: match))
                case .rightClick:
                    steps.append(ActionStep(action: .rightClick, selector: selector, match: match))
                default:
                    break
                }
            case .navigate:
                let url = event.url.map(AuditRedactor.redactURL).map(AuditRedactor.sanitizeConsoleText)
                steps.append(ActionStep(action: didNavigate ? .navigate : .openURL, url: url))
                didNavigate = true
            case .pressKey:
                steps.append(ActionStep(action: .pressKey, key: event.key, modifiers: event.modifiers))
            case .humanStep:
                let reason = event.reason.map(AuditRedactor.sanitizeConsoleText) ?? "Complete this step manually"
                if let step = makeHumanStep?(reason) {
                    steps.append(step)
                } else {
                    issues.append(.init(severity: .warning, field: "steps",
                                        message: "A manual step was not added. Review the recording before replay."))
                }
            }
        }

        let name = slug(suggestedName ?? "chrome-recording", fallback: "chrome-recording")
        var validation = SkillValidator.validate(name: name, target: "browser", steps: steps, urlPattern: urlPattern, mode: .save)
        validation.issues += issues
        return SkillDraft(name: name, description: "", target: "browser", urlPattern: urlPattern, steps: steps,
                          autoParameterizedCount: names.count, sourceLabel: "Chrome recording", validation: validation)
    }

    private static func kind(of record: SessionTraceRecord) -> String {
        if record.targetKind == "browser" || record.targetKind == "native" { return record.targetKind }
        return SkillValidator.effectiveTarget(target: nil, steps: record.steps.map(\.step),
                                              urlPattern: record.url, app: record.appName) ?? "native"
    }

    private static func pattern(for url: String?) -> String? {
        guard let url, SkillValidator.permitsNavigation(url, mode: .runtimeExpanded) else { return nil }
        let clean = AuditRedactor.redactURL(url)
        var components = URLComponents(string: clean)
        if components?.scheme == nil && components?.host == nil {
            components = URLComponents(string: "https://" + clean)
        }
        guard let scheme = components?.scheme?.lowercased() ?? (components?.host == nil ? nil : "https"),
              scheme == "http" || scheme == "https",
              let host = SkillValidator.sanitizedHost(clean) else { return nil }
        let port = components?.port.map { ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)/*"
    }

    private static func slug(_ value: String, fallback: String) -> String {
        let clean = AuditRedactor.sanitizeConsoleText(value).folding(options: .diacriticInsensitive, locale: nil).lowercased()
        let words = clean.split { !$0.isLetter && !$0.isNumber }
        let name = String(words.joined(separator: "-").prefix(120)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return name.isEmpty ? fallback : name
    }

    private struct ParameterNames {
        var used: Set<String>
        private(set) var count = 0

        init(reserved: Set<String> = []) { used = reserved }

        mutating func uniquify(_ value: String?) -> String? {
            guard let value, let name = SessionTraceStore.placeholderName(value) else { return value }
            return allocate(name)
        }

        mutating func allocate(_ base: String) -> String {
            var suffix = 1
            var name = base
            while !used.insert(name).inserted {
                suffix += 1
                name = "\(base)_\(suffix)"
            }
            count += 1
            return "{{\(name)}}"
        }
    }
}
