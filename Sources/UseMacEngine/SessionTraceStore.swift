import Darwin
import Foundation
import UseMacProtocol

/// Local replay inputs. Audit exports and problem reports only receive AuditEntry, never these records.
public final class SessionTraceStore: @unchecked Sendable {
    public static var defaultDirectory: URL {
        AuditLogStore.defaultDirectory.deletingLastPathComponent()
            .appendingPathComponent("skill-traces", isDirectory: true)
    }

    public let directory: URL
    private let queue = DispatchQueue(label: "app.usemac.skill-traces", qos: .utility)
    private let generationLock = NSLock()
    private var generation: UInt64 = 0
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public var deletionGeneration: UInt64 { generationLock.withLock { generation } }

    public init(directory: URL = SessionTraceStore.defaultDirectory) {
        self.directory = directory
    }

    public func append(_ record: SessionTraceRecord) {
        let recordText = AuditLogSettings.recordsTypedText
        generationLock.withLock {
            let enqueuedGeneration = generation
            queue.async { [self] in
                guard enqueuedGeneration == deletionGeneration else { return }
                // Enforce privacy at the write boundary, even when a caller constructs a raw record.
                let sanitized = Self.sanitizeRecord(record, recordText: recordText && AuditLogSettings.recordsTypedText)
                write(sanitized)
            }
        }
    }

    public func records(forAuditEntryIds entryIds: Set<String>, taskId: String?) -> [SessionTraceRecord] {
        queue.sync {
            var matches: [SessionTraceRecord] = []
            visitRecords { record in
                if entryIds.contains(record.auditEntryId) || (taskId != nil && record.taskId == taskId) {
                    matches.append(record)
                }
                return false
            }
            return matches.sorted { $0.timestampMs < $1.timestampMs }
        }
    }

    public func hasTrace(forAuditEntryIds entryIds: Set<String>, taskId: String?) -> Bool {
        queue.sync {
            visitRecords { entryIds.contains($0.auditEntryId) || (taskId != nil && $0.taskId == taskId) }
        }
    }

    public func prune(retentionDays: Int, now: Date = Date()) {
        queue.sync {
            let days = min(max(1, retentionDays), 3650)
            guard let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: now) else { return }
            let cutoffDay = AuditLogStore.dayString(for: cutoff)
            for file in dayFiles() where file.day < cutoffDay {
                try? FileManager.default.removeItem(at: file.url)
            }
        }
    }

    public func clearAll() {
        let removal = DispatchWorkItem { [self] in
            for file in dayFiles() {
                try? FileManager.default.removeItem(at: file.url)
            }
        }
        generationLock.withLock {
            generation &+= 1
            queue.async(execute: removal)
        }
        removal.wait()
    }

    public func flush() {
        queue.sync {}
    }

    public static func sanitizeStep(
        _ step: ActionStep,
        resolvedTarget: ResolvedSemanticTarget?,
        recordText: Bool = AuditLogSettings.recordsTypedText,
        paramIndex: inout Int
    ) -> SessionTraceStep {
        sanitizeStep(step, resolvedTarget: resolvedTarget, recordText: recordText,
                     privateValues: privateValues(in: step, target: resolvedTarget, recordText: recordText),
                     preservingParameters: false, paramIndex: &paramIndex)
    }

    private static func sanitizeStep(
        _ step: ActionStep,
        resolvedTarget: ResolvedSemanticTarget?,
        recordText: Bool,
        privateValues: Set<String>,
        preservingParameters: Bool,
        paramIndex: inout Int
    ) -> SessionTraceStep {
        let clean: (String?) -> String? = { scrub($0, removing: privateValues) }
        let cleanURL: (String?) -> String? = { clean($0.map(AuditRedactor.redactURL)) }
        var step = step
        let secure = isSecure(step, resolvedTarget)
        let target = resolvedTarget.map { resolved in
            ResolvedSemanticTarget(selector: clean(resolved.selector),
                                   match: sanitizedMatch(resolved.match, keepValue: recordText && !secure, clean: clean),
                                   isSecureField: secure ? true : resolved.isSecureField, paramHint: clean(resolved.paramHint))
        }

        if SkillValidator.isEphemeralElementRef(step.elementId) {
            step.elementId = nil
            step.selector = target?.selector ?? step.selector
            step.match = target?.match ?? step.match
        }
        // There is no independently resolved destination or per-field ID in this contract.
        if SkillValidator.isEphemeralElementRef(step.toElementId) { step.toElementId = nil }
        step.selector = clean(step.selector)
        step.toSelector = clean(step.toSelector)
        step.submitSelector = clean(step.submitSelector)
        step.match = sanitizedMatch(step.match, keepValue: recordText && !secure, clean: clean)
        step.toMatch = sanitizedMatch(step.toMatch, keepValue: recordText, clean: clean)
        step.submitMatch = sanitizedMatch(step.submitMatch, keepValue: recordText, clean: clean)
        step.url = cleanURL(step.url)
        step.expectUrl = cleanURL(step.expectUrl)
        step.app = clean(step.app)
        step.actionName = clean(step.actionName)
        step.expectText = clean(step.expectText)
        step.expectNotText = clean(step.expectNotText)
        step.expectTitle = clean(step.expectTitle)
        step.files = step.files?.compactMap(clean)
        step.menuPath = step.menuPath?.compactMap(clean)
        step.modifiers = step.modifiers?.compactMap(clean)

        var firstParamName: String?
        func parameterize(_ value: String, hints: [String?]) -> String {
            let existing = preservingParameters && !privateValues.contains(value) ? placeholderName(value) : nil
            let name = existing ?? parameterName(hints: hints, index: &paramIndex)
            if firstParamName == nil { firstParamName = name }
            return "{{\(name)}}"
        }

        let hints = [target?.paramHint, step.match?.title, target?.match?.title, step.selector, target?.selector]
        let rawText = step.text
        let rawKey = step.key
        if [.type, .setValue].contains(step.action), let text = rawText,
           privateValues.contains(text) || shouldParameterize(text, recordText: recordText, secure: secure) {
            step.text = parameterize(text, hints: hints)
        } else if step.action == .openURL || step.action == .navigate {
            step.text = cleanURL(rawText)
        } else {
            step.text = clean(rawText)
        }

        if let key = printableKey(in: step, key: rawKey ?? rawText),
           shouldParameterize(key, recordText: recordText, secure: secure) {
            // Unmodified printable key presses also enter text. Replay them via a supported text parameter.
            step.action = .type
            step.key = nil
            step.modifiers = nil
            step.text = parameterize(key, hints: hints)
        } else {
            step.key = clean(rawKey)
        }

        if let fields = step.fields {
            step.fields = fields.map { field in
                var field = field
                let fieldSecure = secure || isSensitiveField([field.label, field.selector, field.match?.title, field.match?.text])
                if SkillValidator.isEphemeralElementRef(field.elementId) { field.elementId = nil }
                field.selector = clean(field.selector)
                field.match = sanitizedMatch(field.match, keepValue: recordText && !fieldSecure, clean: clean)
                field.label = clean(field.label)
                if let value = field.value,
                   privateValues.contains(value) || shouldParameterize(value, recordText: recordText, secure: fieldSecure) {
                    field.value = parameterize(value, hints: [field.label, field.match?.title, field.selector])
                } else {
                    field.value = clean(field.value)
                }
                return field
            }
        }

        return SessionTraceStep(step: step, resolvedTarget: target, redactedToParam: firstParamName != nil,
                                suggestedParamName: firstParamName, isCoordinateOnly: SkillValidator.isCoordinateOnly(step))
    }

    static func sanitizeRecord(_ record: SessionTraceRecord, recordText: Bool) -> SessionTraceRecord {
        var record = record
        var paramIndex = 0
        let privateValues = record.steps.reduce(into: Set<String>()) { values, trace in
            values.formUnion(Self.privateValues(in: trace.step, target: trace.resolvedTarget, recordText: recordText,
                                               preservingParameters: trace.redactedToParam))
        }
        record.url = scrub(record.url.map(AuditRedactor.redactURL), removing: privateValues)
        record.appName = scrub(record.appName, removing: privateValues)
        record.browserProfile = scrub(record.browserProfile, removing: privateValues)
        record.steps = record.steps.map { trace in
            var safe = sanitizeStep(trace.step, resolvedTarget: trace.resolvedTarget, recordText: recordText,
                                    privateValues: privateValues, preservingParameters: trace.redactedToParam,
                                    paramIndex: &paramIndex)
            // Preserve already-sanitized caller input without manufacturing new parameters on a second pass.
            safe.redactedToParam = safe.redactedToParam || trace.redactedToParam
            safe.suggestedParamName = safe.suggestedParamName
                ?? trace.suggestedParamName.flatMap { cleanParamName($0, removing: privateValues) }
            safe.sourceUrl = scrub(trace.sourceUrl.map(AuditRedactor.redactURL), removing: privateValues)
            return safe
        }
        return record
    }

    private static func privateValues(
        in step: ActionStep, target: ResolvedSemanticTarget?, recordText: Bool, preservingParameters: Bool = false
    ) -> Set<String> {
        let secure = isSecure(step, target)
        var values: [String] = []
        if [.type, .setValue].contains(step.action), let text = step.text,
           shouldParameterize(text, recordText: recordText, secure: secure) {
            values.append(text)
        }
        if let key = printableKey(in: step, key: step.key ?? step.text),
           shouldParameterize(key, recordText: recordText, secure: secure) {
            values.append(key)
        }
        // Match values can contain text entered earlier, independently of this step's input value.
        if !recordText || secure {
            values += [step.match?.value, target?.match?.value].compactMap { $0 }
        }
        if !recordText {
            values += [step.toMatch?.value, step.submitMatch?.value].compactMap { $0 }
        }
        for field in step.fields ?? [] {
            let fieldSecure = secure || isSensitiveField([field.label, field.selector, field.match?.title, field.match?.text])
            if let value = field.value, shouldParameterize(value, recordText: recordText, secure: fieldSecure) {
                values.append(value)
            }
            if (!recordText || fieldSecure), let value = field.match?.value {
                values.append(value)
            }
        }
        return Set(values.filter { !$0.isEmpty && (!preservingParameters || placeholderName($0) == nil) })
    }

    static func isSensitiveField(_ hints: [String?]) -> Bool {
        let pattern = #"(?i)password|passwd|secret|token|totp|otp|2fa|cvv|cvc|(?:^|[^a-z0-9])(?:pin|ssn|cpf|key)(?:$|[^a-z0-9])|(?:api|access|private|security|encryption)key|pincode|pinfield|pinnumber"#
        return hints.compactMap { $0 }.contains { hint in
            let separated = hint.replacingOccurrences(of: #"(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])"#,
                                                      with: "_", options: .regularExpression)
            return separated.range(of: pattern, options: .regularExpression) != nil
        }
    }

    private static func isSecure(_ step: ActionStep, _ target: ResolvedSemanticTarget?) -> Bool {
        target?.isSecureField == true ||
            isSensitiveField([target?.paramHint, target?.selector, target?.match?.title, target?.match?.text,
                              step.selector, step.match?.title, step.match?.text])
    }

    private static func shouldParameterize(_ value: String, recordText: Bool, secure: Bool) -> Bool {
        !recordText || secure || AuditRedactor.sanitizeConsoleText(value) != value
    }

    private static func cleanParamName(_ name: String, removing privateValues: Set<String>) -> String? {
        guard scrub(name, removing: privateValues) == name else { return nil }
        return placeholderName("{{\(name)}}")
    }

    private static func printableKey(in step: ActionStep, key: String?) -> String? {
        guard step.action == .pressKey, let key, key.count == 1,
              (step.modifiers ?? []).allSatisfy({ ModifierAliases.modifier(named: $0) == .shift }) else { return nil }
        return key
    }

    static func placeholderName(_ value: String) -> String? {
        guard value.range(of: #"\A\{\{[a-zA-Z0-9_-]{1,120}\}\}\z"#, options: .regularExpression) != nil,
              AuditRedactor.scrubSensitivePatterns(in: value) == value else { return nil }
        return String(value.dropFirst(2).dropLast(2))
    }

    static func parameterName(hints: [String?], index: inout Int) -> String {
        index += 1
        for hint in hints.compactMap({ $0 }) {
            let slug = hint.lowercased()
                .split { !$0.isASCII || (!$0.isLetter && !$0.isNumber) }
                .joined(separator: "_")
            guard !slug.isEmpty, !slug.contains("redacted"), AuditRedactor.scrubSensitivePatterns(in: slug) == slug else { continue }
            let prefix = slug.first?.isNumber == true ? "input_" : ""
            return prefix + String(slug.prefix(64))
        }
        return "input_\(index)"
    }

    private static func sanitizedMatch(
        _ original: ElementMatch?, keepValue: Bool, clean: (String?) -> String?
    ) -> ElementMatch? {
        guard var match = original else { return nil }
        match.title = clean(match.title)
        let role = match.role.map(ElementMatcher.normalizeRole)
        // Match text can be read from AXValue, not just a title, for an editable or unspecified role.
        let mayMatchTypedText = role == nil || ["textfield", "textarea", "searchfield", "combobox", "input"].contains(role ?? "")
        match.text = keepValue || !mayMatchTypedText ? clean(match.text) : nil
        match.role = clean(match.role)
        match.value = keepValue ? clean(match.value) : nil
        return match.isEmpty ? nil : match
    }

    private static func scrub(_ value: String?, removing privateValues: Set<String>) -> String? {
        guard var value else { return nil }
        if privateValues.contains(value) { return nil }
        for secret in privateValues.sorted(by: { $0.count > $1.count }) where secret.count >= AuditRedactor.minimumScrubLength {
            value = value.replacingOccurrences(of: secret, with: "[redacted]")
        }
        return AuditRedactor.sanitizeConsoleText(value)
    }

    private func write(_ record: SessionTraceRecord) {
        guard var line = try? encoder.encode(record) else { return }
        line.append(0x0A)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            return
        }
        let directoryFD = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { return }
        defer { Darwin.close(directoryFD) }
        guard fchmod(directoryFD, 0o700) == 0 else { return }
        let day = AuditLogStore.dayString(forTimestampMs: record.timestampMs)
        let name = "trace-\(day).jsonl"
        let fd = Darwin.openat(directoryFD, name, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, fchmod(fd, 0o600) == 0 else { return }
        line.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, base + offset, buffer.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { return }
                offset += written
            }
        }
    }

    private func dayFiles() -> [(day: String, url: URL)] {
        guard let info = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              info.isDirectory == true, info.isSymbolicLink != true else { return [] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { name in
            guard name.hasPrefix("trace-"),
                  let day = AuditLogStore.day(fromFileName: "audit-" + name.dropFirst("trace-".count)) else { return nil }
            return (day, directory.appendingPathComponent(name))
        }.sorted { $0.day < $1.day }
    }

    @discardableResult
    private func visitRecords(until matches: (SessionTraceRecord) -> Bool) -> Bool {
        for file in dayFiles() {
            guard let info = try? file.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  info.isRegularFile == true, info.isSymbolicLink != true,
                  let data = try? Data(contentsOf: file.url) else { continue }
            for line in data.split(separator: 0x0A) {
                if let record = try? decoder.decode(SessionTraceRecord.self, from: Data(line)), matches(record) {
                    return true
                }
            }
        }
        return false
    }
}
