import Foundation

/// What a macOS notification about an Ask prompt says. Only the app posts it, to remind someone working in another
/// app or Space that a prompt is waiting next to the HUD.
///
/// A notification never answers a prompt: it has no action buttons, and clicking it only brings the prompt forward.
/// It also shows in Notification Center and can show on the lock screen, so it says less than the prompt does: the
/// agent, the kinds of step and the target, never the step lines (which can hold a file path or a short page
/// script).
public struct ApprovalNotificationContent: Equatable, Sendable {
    public enum Kind: String, Sendable {
        /// The prompt is on screen, waiting for a click.
        case waiting
        /// Nobody answered in time; the request was denied with `APPROVAL_TIMEOUT`.
        case expired
    }

    public var kind: Kind
    public var promptId: String
    public var title: String
    public var body: String

    public init(kind: Kind, promptId: String, title: String, body: String) {
        self.kind = kind
        self.promptId = promptId
        self.title = title
        self.body = body
    }
}

public enum ApprovalNotificationText {
    /// The app-only setting, in plain UserDefaults. It is not a safety limit (turning it off removes a reminder,
    /// not a check), so it is not part of the safety seal.
    public static let enabledDefaultsKey = "usemac.notifications.approvalPrompts"
    public static let settingTitle = "Notify me when an agent asks for approval"
    public static let waitingTitle = "UseMac needs your approval"
    public static let expiredTitle = "UseMac request expired"
    public static let answerHint = "Answer in the prompt next to the UseMac preview."
    /// A prompt that leaves the screen this close to its deadline, without a click, timed out.
    public static let expiryToleranceSeconds: TimeInterval = 1

    /// On by default: nil (never set) is on.
    public static func isEnabled(storedValue: Any?) -> Bool {
        (storedValue as? Bool) ?? true
    }

    /// `UNUserNotificationCenter.current()` raises an exception in a process without an app bundle (`swift run`,
    /// XCTest), so the app uses it only when the main bundle has an identifier and is an `.app`.
    public static func canUseNotificationCenter(bundleIdentifier: String?, bundleURL: URL) -> Bool {
        guard let id = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            return false
        }
        return bundleURL.pathExtension.lowercased() == "app"
    }

    /// One identifier per prompt, so the expired notice replaces the waiting one.
    public static func requestIdentifier(promptId: String) -> String {
        "usemac.approval." + promptId
    }

    public static func waiting(_ prompt: ApprovalPrompt) -> ApprovalNotificationContent {
        let agent = agentLabel(prompt.agentName)
        let target = targetLabel(prompt.target)
        let what: String
        if actionPhrases(prompt.kinds).isEmpty {
            what = "act in \(target), which you set to Ask."
        } else {
            what = "\(actionPhrase(prompt.kinds)) in \(target)."
        }
        return ApprovalNotificationContent(
            kind: .waiting,
            promptId: prompt.id,
            title: waitingTitle,
            body: "\(agent) wants to \(what) \(answerHint)"
        )
    }

    public static func expired(_ prompt: ApprovalPrompt) -> ApprovalNotificationContent {
        let agent = agentLabel(prompt.agentName)
        let target = targetLabel(prompt.target)
        let seconds = max(1, Int(prompt.deadline.timeIntervalSince(prompt.createdAt).rounded()))
        let owner = agent == anyAgent ? "An agent's" : "\(agent)'s"
        return ApprovalNotificationContent(
            kind: .expired,
            promptId: prompt.id,
            title: expiredTitle,
            body: "\(owner) request to \(actionPhrase(prompt.kinds)) in \(target) got no answer within \(seconds) s, "
                + "so nothing was run. Click to open History."
        )
    }

    // MARK: - Pieces

    static let anyAgent = "An agent"

    static func agentLabel(_ name: String?) -> String {
        ApprovalText.clean(name, limit: 40) ?? anyAgent
    }

    /// The kinds of step, in a fixed order, as phrases. A target rule alone adds none.
    static func actionPhrases(_ kinds: Set<ApprovalKind>) -> [String] {
        var phrases: [String] = []
        if kinds.contains(.shortcut) { phrases.append("press a ⌘ or ⌃ shortcut") }
        if kinds.contains(.upload) { phrases.append("upload or save a file") }
        if kinds.contains(.script) { phrases.append("run a script in a page") }
        return phrases
    }

    static func actionPhrase(_ kinds: Set<ApprovalKind>) -> String {
        let phrases = actionPhrases(kinds)
        guard let last = phrases.last else { return "act" }
        guard phrases.count > 1 else { return last }
        return phrases.dropLast().joined(separator: ", ") + " and " + last
    }

    /// The prompt's target, one line, capped. The target names an app or a tab with its host only; anything that
    /// still looks like a URL is cut down to its host anyway, and a word with "@" is dropped, so a path, query or
    /// credentials never show.
    static func targetLabel(_ target: String) -> String {
        guard let line = ApprovalText.clean(target, limit: 4096) else { return "an app" }
        let words = line.split(separator: " ").map { word -> String in
            let text = String(word)
            if text.contains("://") {
                let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "()[]<>\"',;"))
                let host = URL(string: trimmed)?.host
                return host.flatMap { ApprovalText.clean($0, limit: 60) } ?? "a web page"
            }
            return text.contains("@") ? "…" : text
        }
        return ApprovalText.clean(words.joined(separator: " "), limit: 90) ?? "an app"
    }
}

/// How a prompt left the screen.
public enum ApprovalNotificationDeparture: Equatable, Sendable {
    /// The user clicked Allow or Deny.
    case answered
    /// It reached its deadline without a click (`APPROVAL_TIMEOUT`).
    case expired
    /// It stopped waiting early: the mode changed or the Kill Switch was used.
    case withdrawn
}

/// Turns what the prompt window sees (the prompt on screen, a click that answered it) into notifications to post or
/// remove. Pure, so the app's notifier only carries the actions out.
public struct ApprovalNotificationPlanner: Sendable {
    public enum Action: Equatable, Sendable {
        case post(identifier: String, content: ApprovalNotificationContent)
        case remove(identifier: String)
    }

    /// The prompt on screen, as last seen (its deadline can grow when it reaches the screen from the queue).
    public private(set) var shown: ApprovalPrompt?
    private var answered: Set<String> = []

    public init() {}

    public static func departure(of prompt: ApprovalPrompt, answeredByUser: Bool, now: Date) -> ApprovalNotificationDeparture {
        if answeredByUser { return .answered }
        let expiresAt = prompt.deadline.addingTimeInterval(-ApprovalNotificationText.expiryToleranceSeconds)
        return now >= expiresAt ? .expired : .withdrawn
    }

    /// The prompt on screen answered by a physical click (the broker accepted the decision).
    public mutating func markAnswered(promptId: String) {
        guard shown?.id == promptId else { return }
        answered.insert(promptId)
    }

    /// The prompt on screen changed (or was refreshed). `enabled` is the user's setting; `canPost` is false without
    /// an app bundle, and then nothing at all reaches the notification center.
    public mutating func promptChanged(
        to prompt: ApprovalPrompt?,
        now: Date,
        enabled: Bool,
        canPost: Bool
    ) -> [Action] {
        var actions: [Action] = []
        if let old = shown, old.id != prompt?.id {
            let identifier = ApprovalNotificationText.requestIdentifier(promptId: old.id)
            let how = Self.departure(of: old, answeredByUser: answered.contains(old.id), now: now)
            if how == .expired, enabled {
                // Same identifier: the expired notice replaces the waiting one.
                actions.append(.post(identifier: identifier, content: ApprovalNotificationText.expired(old)))
            } else {
                actions.append(.remove(identifier: identifier))
            }
            answered.remove(old.id)
            shown = nil
        }
        if let prompt {
            if shown?.id != prompt.id, enabled {
                actions.append(.post(
                    identifier: ApprovalNotificationText.requestIdentifier(promptId: prompt.id),
                    content: ApprovalNotificationText.waiting(prompt)
                ))
            }
            shown = prompt
        }
        return canPost ? actions : []
    }

    /// Whether a post still applies once notification permission comes back: a waiting notice only while its prompt
    /// is still on screen.
    public func stillApplies(_ content: ApprovalNotificationContent) -> Bool {
        switch content.kind {
        case .waiting:
            return shown?.id == content.promptId
        case .expired:
            return true
        }
    }
}
