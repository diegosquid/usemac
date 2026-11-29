import Foundation

/// Keeps the selected preview steady while other targets do work in the background.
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

    /// Whether a new card may take the front when there is no current card or its task has finished.
    public static func frontYieldsToActivity(_ front: Front?) -> Bool {
        guard let front else { return true }
        if front.isWaitingForHuman { return false }
        return front.isCompleted && !front.isBusy
    }

    /// Whether the live preview reacts to an activity at all. Work on a guessed target (the request named no app, so
    /// UseMac fell back to the app in front, usually the user's own) is never shown: only UseMac tabs and apps an
    /// agent named are.
    public static func previewShows(targetGuessed: Bool) -> Bool {
        !targetGuessed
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
