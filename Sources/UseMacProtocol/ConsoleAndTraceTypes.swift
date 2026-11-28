import Foundation

public enum BrowserConsoleLevel: String, Codable, Equatable, Sendable, CaseIterable {
    case error
    case warn
    case info
    case log
    case debug

    public static func normalize(_ raw: String) -> BrowserConsoleLevel {
        switch raw {
        case "error", "assert", "exception":
            return .error
        case "warn", "warning":
            return .warn
        case "info":
            return .info
        case "debug", "verbose":
            return .debug
        default:
            return .log
        }
    }
}

public struct BrowserConsoleEntry: Codable, Equatable, Sendable {
    public var seq: Int
    public var level: BrowserConsoleLevel
    public var source: String
    public var text: String
    public var url: String?
    public var line: Int?
    public var column: Int?
    public var stack: String?
    public var timestampMs: Int64
    public var tabId: Int?
    public var documentId: Int?
    public var frameOrigin: String?
    public var isOOPIF: Bool?

    public init(
        seq: Int,
        level: BrowserConsoleLevel,
        source: String,
        text: String,
        url: String? = nil,
        line: Int? = nil,
        column: Int? = nil,
        stack: String? = nil,
        timestampMs: Int64,
        tabId: Int? = nil,
        documentId: Int? = nil,
        frameOrigin: String? = nil,
        isOOPIF: Bool? = nil
    ) {
        self.seq = seq
        self.level = level
        self.source = source
        self.text = text
        self.url = url
        self.line = line
        self.column = column
        self.stack = stack
        self.timestampMs = timestampMs
        self.tabId = tabId
        self.documentId = documentId
        self.frameOrigin = frameOrigin
        self.isOOPIF = isOOPIF
    }
}

public struct BrowserConsoleExtractPayload: Codable, Equatable, Sendable {
    public var entries: [BrowserConsoleEntry]
    public var droppedCount: Int
    public var repeatedCount: Int

    public init(entries: [BrowserConsoleEntry], droppedCount: Int, repeatedCount: Int) {
        self.entries = entries
        self.droppedCount = droppedCount
        self.repeatedCount = repeatedCount
    }
}

public struct ResolvedSemanticTarget: Codable, Equatable, Sendable {
    public var selector: String?
    public var match: ElementMatch?
    public var isSecureField: Bool?
    public var paramHint: String?

    public init(
        selector: String? = nil,
        match: ElementMatch? = nil,
        isSecureField: Bool? = nil,
        paramHint: String? = nil
    ) {
        self.selector = selector
        self.match = match
        self.isSecureField = isSecureField
        self.paramHint = paramHint
    }
}

public struct SessionTraceStep: Codable, Equatable, Sendable {
    public var step: ActionStep
    public var resolvedTarget: ResolvedSemanticTarget?
    public var redactedToParam: Bool
    public var suggestedParamName: String?
    public var sourceUrl: String?
    public var isCoordinateOnly: Bool

    public init(
        step: ActionStep,
        resolvedTarget: ResolvedSemanticTarget? = nil,
        redactedToParam: Bool,
        suggestedParamName: String? = nil,
        sourceUrl: String? = nil,
        isCoordinateOnly: Bool
    ) {
        self.step = step
        self.resolvedTarget = resolvedTarget
        self.redactedToParam = redactedToParam
        self.suggestedParamName = suggestedParamName
        self.sourceUrl = sourceUrl
        self.isCoordinateOnly = isCoordinateOnly
    }
}

public struct SessionTraceRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var auditEntryId: String
    public var taskId: String?
    public var timestampMs: Int64
    public var method: String
    public var targetKind: String
    public var appName: String?
    public var appBundleId: String?
    public var browserProfile: String?
    public var url: String?
    public var steps: [SessionTraceStep]

    public init(
        id: String,
        auditEntryId: String,
        taskId: String? = nil,
        timestampMs: Int64,
        method: String,
        targetKind: String,
        appName: String? = nil,
        appBundleId: String? = nil,
        browserProfile: String? = nil,
        url: String? = nil,
        steps: [SessionTraceStep]
    ) {
        self.id = id
        self.auditEntryId = auditEntryId
        self.taskId = taskId
        self.timestampMs = timestampMs
        self.method = method
        self.targetKind = targetKind
        self.appName = appName
        self.appBundleId = appBundleId
        self.browserProfile = browserProfile
        self.url = url
        self.steps = steps
    }
}

public struct SkillValidationIssue: Codable, Equatable, Sendable {
    public enum Severity: String, Codable, Equatable, Sendable {
        case error
        case warning
    }

    public var severity: Severity
    public var stepIndex: Int?
    public var field: String?
    public var message: String

    public init(severity: Severity, stepIndex: Int? = nil, field: String? = nil, message: String) {
        self.severity = severity
        self.stepIndex = stepIndex
        self.field = field
        self.message = message
    }
}

public struct SkillValidationReport: Codable, Equatable, Sendable {
    public var issues: [SkillValidationIssue]
    public var sensitiveSummaries: [String]

    public init(issues: [SkillValidationIssue], sensitiveSummaries: [String]) {
        self.issues = issues
        self.sensitiveSummaries = sensitiveSummaries
    }

    public var isValid: Bool { !issues.contains { $0.severity == .error } }
}

public struct SkillDraft: Codable, Equatable, Sendable {
    public var name: String
    public var description: String
    public var target: String
    public var app: String?
    public var urlPattern: String?
    public var steps: [ActionStep]
    public var autoParameterizedCount: Int
    public var sourceLabel: String
    public var validation: SkillValidationReport

    public init(
        name: String,
        description: String,
        target: String,
        app: String? = nil,
        urlPattern: String? = nil,
        steps: [ActionStep],
        autoParameterizedCount: Int,
        sourceLabel: String,
        validation: SkillValidationReport
    ) {
        self.name = name
        self.description = description
        self.target = target
        self.app = app
        self.urlPattern = urlPattern
        self.steps = steps
        self.autoParameterizedCount = autoParameterizedCount
        self.sourceLabel = sourceLabel
        self.validation = validation
    }
}

public enum ChromeRecordedEventKind: String, Codable, Equatable, Sendable, CaseIterable {
    case click
    case doubleClick
    case rightClick
    case setValue
    case select
    case navigate
    case pressKey
    case humanStep
}

/// A recorder event has no payload field for the text or value entered by the user.
public struct ChromeRecordedEvent: Codable, Equatable, Sendable {
    public var recorderId: String
    public var generation: UInt64
    public var seq: Int
    public var tabId: Int
    public var cdpSessionId: String?
    public var frameId: String?
    public var documentId: Int?
    public var kind: ChromeRecordedEventKind
    public var target: ResolvedSemanticTarget?
    public var url: String?
    public var key: String?
    public var modifiers: [String]?
    public var reason: String?
    public var timestampMs: Int64

    public init(
        recorderId: String,
        generation: UInt64,
        seq: Int,
        tabId: Int,
        cdpSessionId: String? = nil,
        frameId: String? = nil,
        documentId: Int? = nil,
        kind: ChromeRecordedEventKind,
        target: ResolvedSemanticTarget? = nil,
        url: String? = nil,
        key: String? = nil,
        modifiers: [String]? = nil,
        reason: String? = nil,
        timestampMs: Int64
    ) {
        self.recorderId = recorderId
        self.generation = generation
        self.seq = seq
        self.tabId = tabId
        self.cdpSessionId = cdpSessionId
        self.frameId = frameId
        self.documentId = documentId
        self.kind = kind
        self.target = target
        self.url = url
        self.key = key
        self.modifiers = modifiers
        self.reason = reason
        self.timestampMs = timestampMs
    }
}
