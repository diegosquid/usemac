import Foundation
import UseMacProtocol

/// Decides which card the live preview shows large.
///
/// With several agents working at once, following each one's latest step made the preview jump between their
/// cards every second. So agent activity never takes the front from a card that is still working. The front changes
/// when it goes away, when it has nothing left to show (an empty placeholder, or a card whose task has finished), or
/// when the deck shuffles: after `shuffleDwell` in front, the next card behind with new work comes forward
/// (`shuffleTarget`). Activity on the other cards updates their own card and nothing else.
public enum PreviewDeckFocus {
    /// Whether a deck holds some card id more than once.
    public static func hasDuplicateIds(_ ids: [String]) -> Bool {
        Set(ids).count != ids.count
    }

    /// The deck with only the first card of each id, in order. The preview draws cards by id, so a deck must never
    /// hold two cards under one id.
    public static func firstOfEachId<Card>(_ cards: [Card], id: (Card) -> String) -> [Card] {
        var seen = Set<String>()
        return cards.filter { seen.insert(id($0)).inserted }
    }

    /// How long a card stays in front at least before the deck shuffles to another one.
    public static let shuffleDwell: TimeInterval = 5

    /// What the shuffle knows about a card.
    public struct ShuffleCard: Equatable, Sendable {
        public var id: String
        public var isCompleted: Bool
        /// When the card's agent last did something there: a step, an observe or a screenshot. Frames don't count.
        public var lastStep: Date?
        /// When the card last left the front, or nil when it never was there.
        public var lastShown: Date?
        public var isWaitingForHuman: Bool = false

        public init(
            id: String,
            isCompleted: Bool = false,
            lastStep: Date? = nil,
            lastShown: Date? = nil,
            isWaitingForHuman: Bool = false
        ) {
            self.id = id
            self.isCompleted = isCompleted
            self.lastStep = lastStep
            self.lastShown = lastShown
            self.isWaitingForHuman = isWaitingForHuman
        }
    }

    /// The card the deck shuffles to now, or nil to keep the front. It needs a front that has been there for
    /// `shuffleDwell` and is not showing its finished check, a deck that isn't paused (pointer over the preview,
    /// automation stopped), and a card behind with work it hasn't shown yet. The first such card in deck order wins.
    public static func shuffleTarget(
        front: ShuffleCard?,
        behind: [ShuffleCard],
        frontSince: Date,
        now: Date,
        paused: Bool
    ) -> String? {
        guard !paused, let front, !front.isCompleted, !front.isWaitingForHuman,
              now.timeIntervalSince(frontSince) >= shuffleDwell else { return nil }
        return behind.first(where: { card in
            guard !card.isCompleted, let step = card.lastStep else { return false }
            guard let shown = card.lastShown else { return true }
            return step > shown
        })?.id
    }

    /// The deck after a shuffle to `target`: it comes forward, the old front goes to the back, and the cards in
    /// between keep their order.
    public static func shuffled(_ ids: [String], to target: String) -> [String] {
        guard let first = ids.first, first != target, let index = ids.firstIndex(of: target) else { return ids }
        var rest = ids
        rest.remove(at: index)
        rest.removeFirst()
        return [target] + rest + [first]
    }

    /// What the deck knows about its front card.
    public struct Front: Equatable, Sendable {
        public var isBrowser: Bool
        public var browserTabId: Int?
        public var appPid: Int32?
        public var hasPreview: Bool
        public var isBusy: Bool
        public var isCompleted: Bool
        public var isWaitingForHuman: Bool = false

        public init(
            isBrowser: Bool,
            browserTabId: Int? = nil,
            appPid: Int32? = nil,
            hasPreview: Bool = false,
            isBusy: Bool = false,
            isCompleted: Bool = false,
            isWaitingForHuman: Bool = false
        ) {
            self.isBrowser = isBrowser
            self.browserTabId = browserTabId
            self.appPid = appPid
            self.hasPreview = hasPreview
            self.isBusy = isBusy
            self.isCompleted = isCompleted
            self.isWaitingForHuman = isWaitingForHuman
        }
    }

    /// Whether agent activity may bring another card to the front. True with no front card, with an empty browser
    /// placeholder (a `task_start` that named no tab yet), and with a front card whose task has finished.
    public static func frontYieldsToActivity(_ front: Front?) -> Bool {
        guard let front else { return true }
        if front.isWaitingForHuman { return false }
        if front.isBrowser && front.browserTabId == nil && !front.hasPreview {
            return true
        }
        return front.isCompleted && !front.isBusy
    }

    /// Whether the live preview reacts to an activity at all. Work on a guessed target (the request named no app, so
    /// UseMac fell back to the app in front, usually the user's own) is never shown: only UseMac tabs and apps an
    /// agent named are.
    public static func previewShows(targetGuessed: Bool) -> Bool {
        !targetGuessed
    }

    /// Whether an activity may add a card the deck does not have yet. A Chrome tab's card only comes from a real
    /// frame of that tab, never from a step: a step can name a tab that is closed or not UseMac's, and its card would
    /// stay empty. A browser activity that names no tab (a task that has not opened one yet) may add the placeholder.
    public static func activityAddsCard(isBrowser: Bool, namesTab: Bool, success: Bool) -> Bool {
        guard isBrowser else { return true }
        return !namesTab && success
    }

    /// Downloads and other profile-wide observations have no tab to preview. Only an existing tab of the same
    /// task and profile can show their status, without changing which card is in front.
    public struct ProfileObservation {
        private let taskId: String?
        public let profile: String

        public init?(_ item: LiveActivityItem) {
            guard item.kind == .observe, item.browserTabId == nil, let profile = item.browserProfile else {
                return nil
            }
            self.profile = profile
            taskId = item.taskId
        }

        public func matchesCard(tabId: Int?, profile: String?, taskId: String?) -> Bool {
            guard tabId != nil, let observationTask = self.taskId, !observationTask.isEmpty else { return false }
            return taskId == observationTask && profile?.caseInsensitiveCompare(self.profile) == .orderedSame
        }
    }

    /// True when an activity is another card's work, so it must not drive the large preview (its caption, cursor,
    /// click pulse or stream target). Activity that names neither a tab nor an app, and native work in a Chromium
    /// browser (which can be the front tab's own page), counts as the front card's.
    public static func isBackgroundActivity(front: Front?, tabId: Int?, appPid: Int32?, isChromiumApp: Bool) -> Bool {
        guard let front, !frontYieldsToActivity(front) else { return false }
        if let tabId {
            return front.browserTabId != tabId
        }
        guard let appPid, !isChromiumApp else { return false }
        return front.isBrowser || front.appPid != appPid
    }
}
