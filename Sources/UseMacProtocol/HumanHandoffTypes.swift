import Foundation

public enum HumanHandoffAction: String, Codable, Equatable, Sendable, CaseIterable {
    case start
    case await
    case status
    case cancel
}

public enum HumanHandoffStatus: String, Codable, Equatable, Sendable, CaseIterable {
    case running = "running"
    case waitingForHuman = "waiting_for_human"
    case pending = "pending"
    case completed = "completed"
    case autoResumed = "auto_resumed"
    case cancelled = "cancelled"
    case timedOut = "timed_out"

    public var isTerminal: Bool {
        switch self {
        case .completed, .autoResumed, .cancelled, .timedOut:
            return true
        case .running, .waitingForHuman, .pending:
            return false
        }
    }

    public var isActive: Bool { !isTerminal }
}

public enum HumanHandoffTargetKind: String, Codable, Equatable, Hashable, Sendable {
    case native
    case browser
}

public struct HumanHandoffTargetIdentity: Codable, Equatable, Hashable, Sendable {
    public var kind: HumanHandoffTargetKind
    public var appName: String?
    public var bundleId: String?
    public var pid: Int32?
    public var windowId: UInt32?
    public var windowTitle: String?
    public var browserProfile: String?
    public var extensionInstanceId: String?
    public var browserTabId: Int?
    public var browserUrl: String?
    public var targetDisplayName: String

    public init(
        kind: HumanHandoffTargetKind,
        appName: String? = nil,
        bundleId: String? = nil,
        pid: Int32? = nil,
        windowId: UInt32? = nil,
        windowTitle: String? = nil,
        browserProfile: String? = nil,
        extensionInstanceId: String? = nil,
        browserTabId: Int? = nil,
        browserUrl: String? = nil,
        targetDisplayName: String
    ) {
        self.kind = kind
        self.appName = appName
        self.bundleId = bundleId
        self.pid = pid
        self.windowId = windowId
        self.windowTitle = windowTitle
        self.browserProfile = browserProfile
        self.extensionInstanceId = extensionInstanceId
        self.browserTabId = browserTabId
        self.browserUrl = browserUrl
        self.targetDisplayName = targetDisplayName
    }
}

/// Optional conditions for automatically resuming a handoff, named as in `ActionStep`.
public struct HumanHandoffPredicate: Codable, Equatable, Sendable {
    public var expectUrl: String?
    public var expectText: String?
    public var expectTitle: String?
    public var selector: String?
    public var match: ElementMatch?

    public init(
        expectUrl: String? = nil,
        expectText: String? = nil,
        expectTitle: String? = nil,
        selector: String? = nil,
        match: ElementMatch? = nil
    ) {
        self.expectUrl = expectUrl
        self.expectText = expectText
        self.expectTitle = expectTitle
        self.selector = selector
        self.match = match
    }

    public var isEmpty: Bool {
        [expectUrl, expectText, expectTitle, selector].allSatisfy {
            $0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
        } && match?.isEmpty != false
    }
}

public struct HumanHandoffParams: Codable, Equatable, Sendable {
    public var operation: HumanHandoffAction?
    public var handoffId: String?
    public var reason: String?
    public var title: String?
    public var app: String?
    public var window: String?
    public var profile: String?
    public var tabId: Int?
    public var expectUrl: String?
    public var expectText: String?
    public var expectTitle: String?
    public var selector: String?
    public var match: ElementMatch?
    public var timeoutMs: Int?
    public var waitSliceMs: Int?

    public init(
        operation: HumanHandoffAction? = nil,
        handoffId: String? = nil,
        reason: String? = nil,
        title: String? = nil,
        app: String? = nil,
        window: String? = nil,
        profile: String? = nil,
        tabId: Int? = nil,
        expectUrl: String? = nil,
        expectText: String? = nil,
        expectTitle: String? = nil,
        selector: String? = nil,
        match: ElementMatch? = nil,
        timeoutMs: Int? = nil,
        waitSliceMs: Int? = nil
    ) {
        self.operation = operation
        self.handoffId = handoffId
        self.reason = reason
        self.title = title
        self.app = app
        self.window = window
        self.profile = profile
        self.tabId = tabId
        self.expectUrl = expectUrl
        self.expectText = expectText
        self.expectTitle = expectTitle
        self.selector = selector
        self.match = match
        self.timeoutMs = timeoutMs
        self.waitSliceMs = waitSliceMs
    }

    private enum CodingKeys: String, CodingKey {
        case operation, handoffId, reason, title, app, window, profile, tabId
        case expectUrl, expectText, expectTitle, selector, match, timeoutMs, waitSliceMs
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case action
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if c.contains(.operation) {
            self.operation = try c.decodeIfPresent(HumanHandoffAction.self, forKey: .operation)
        } else {
            let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
            self.operation = try legacy.decodeIfPresent(HumanHandoffAction.self, forKey: .action)
        }
        self.handoffId = try c.decodeIfPresent(String.self, forKey: .handoffId)
        self.reason = try c.decodeIfPresent(String.self, forKey: .reason)
        self.title = try c.decodeIfPresent(String.self, forKey: .title)
        self.app = try c.decodeIfPresent(String.self, forKey: .app)
        self.window = try c.decodeIfPresent(String.self, forKey: .window)
        self.profile = try c.decodeIfPresent(String.self, forKey: .profile)
        self.tabId = try c.decodeIfPresent(Int.self, forKey: .tabId)
        self.expectUrl = try c.decodeIfPresent(String.self, forKey: .expectUrl)
        self.expectText = try c.decodeIfPresent(String.self, forKey: .expectText)
        self.expectTitle = try c.decodeIfPresent(String.self, forKey: .expectTitle)
        self.selector = try c.decodeIfPresent(String.self, forKey: .selector)
        self.match = try c.decodeIfPresent(ElementMatch.self, forKey: .match)
        self.timeoutMs = try c.decodeIfPresent(Int.self, forKey: .timeoutMs)
        self.waitSliceMs = try c.decodeIfPresent(Int.self, forKey: .waitSliceMs)
    }

    public var effectiveOperation: HumanHandoffAction {
        if let operation { return operation }
        if handoffId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            return .await
        }
        return .start
    }

    public var predicate: HumanHandoffPredicate? {
        let predicate = HumanHandoffPredicate(
            expectUrl: expectUrl,
            expectText: expectText,
            expectTitle: expectTitle,
            selector: selector,
            match: match
        )
        return predicate.isEmpty ? nil : predicate
    }
}

public struct HumanHandoffResult: Codable, Equatable, Sendable {
    public var handoffId: String
    public var status: HumanHandoffStatus
    public var reason: String
    public var title: String?
    public var target: String
    public var appPid: Int32?
    public var windowId: UInt32?
    public var browserProfile: String?
    public var browserTabId: Int?
    public var elapsedMs: Int
    public var remainingMs: Int
    public var matchedCondition: String?
    public var userFocusedTarget: Bool
    public var snapshot: WindowSnapshot?
    public var actionResult: BatchActionResult?
    public var skillRun: SkillRunResult?
    public var message: String?

    public init(
        handoffId: String,
        status: HumanHandoffStatus,
        reason: String,
        title: String? = nil,
        target: String,
        appPid: Int32? = nil,
        windowId: UInt32? = nil,
        browserProfile: String? = nil,
        browserTabId: Int? = nil,
        elapsedMs: Int,
        remainingMs: Int,
        matchedCondition: String? = nil,
        userFocusedTarget: Bool,
        snapshot: WindowSnapshot? = nil,
        actionResult: BatchActionResult? = nil,
        skillRun: SkillRunResult? = nil,
        message: String? = nil
    ) {
        self.handoffId = handoffId
        self.status = status
        self.reason = reason
        self.title = title
        self.target = target
        self.appPid = appPid
        self.windowId = windowId
        self.browserProfile = browserProfile
        self.browserTabId = browserTabId
        self.elapsedMs = elapsedMs
        self.remainingMs = remainingMs
        self.matchedCondition = matchedCondition
        self.userFocusedTarget = userFocusedTarget
        self.snapshot = snapshot
        self.actionResult = actionResult
        self.skillRun = skillRun
        self.message = message
    }
}

/// A value snapshot for the HUD, with no window or accessibility references.
public struct HumanHandoffPrompt: Codable, Equatable, Identifiable, Sendable {
    /// The corresponding handoff ID.
    public var id: String
    public var generation: UInt64
    public var title: String
    public var reason: String
    public var target: HumanHandoffTargetIdentity
    public var taskId: String?
    public var agentName: String?
    public var createdAt: Date
    public var deadline: Date
    public var waitingBehind: Int
    public var userTookOver: Bool
    public var hasAutoResumePredicate: Bool

    public init(
        id: String,
        generation: UInt64,
        title: String,
        reason: String,
        target: HumanHandoffTargetIdentity,
        taskId: String? = nil,
        agentName: String? = nil,
        createdAt: Date,
        deadline: Date,
        waitingBehind: Int,
        userTookOver: Bool,
        hasAutoResumePredicate: Bool
    ) {
        self.id = id
        self.generation = generation
        self.title = title
        self.reason = reason
        self.target = target
        self.taskId = taskId
        self.agentName = agentName
        self.createdAt = createdAt
        self.deadline = deadline
        self.waitingBehind = waitingBehind
        self.userTookOver = userTookOver
        self.hasAutoResumePredicate = hasAutoResumePredicate
    }
}

public enum HumanHandoffTiming: Sendable {
    public static let defaultTimeoutMs = 300_000
    public static let minTimeoutMs = 5_000
    public static let maxTimeoutMs = 900_000
    public static let mcpWaitSliceMs = 45_000
    public static let mcpSliceSocketMarginMs = 15_000
    public static let terminalRetentionSeconds: TimeInterval = 120
    public static let maxActiveOperations = 32
    public static let maxRetainedTerminalResults = 64
    public static let predicatePollIntervalMs = 800
    public static let taskHeartbeatSeconds: TimeInterval = 30

    public static func clampedTimeoutMs(_ raw: Int?) -> Int {
        guard let raw, raw > 0 else { return defaultTimeoutMs }
        return min(max(raw, minTimeoutMs), maxTimeoutMs)
    }
}
