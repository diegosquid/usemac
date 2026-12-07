import Foundation

/// Keeps a browser card's shape steady while its frames come from different captures of the same viewport.
///
/// The extension sends screencast frames (`960×447`), full Retina screenshots (`3400×1584`) and observe/act
/// screenshots (`1280×597`) of one tab. Each is rounded to whole pixels, so their width/height ratios differ in the
/// third or fourth digit. Taking every frame's exact ratio resized the preview stack (and moved the panel) by
/// fractions of a point on every switch between them.
public enum BrowserPreviewAspect {
    /// The largest relative change still read as rounding between captures of the same viewport. A real resize of the
    /// tab's window that changes the shape by more than this shows at once; a smaller one only crops the back card
    /// by less than this, which the stack draws aspect-fill.
    public static let jitterTolerance = 0.015

    /// The aspect ratio a card shows after a frame of `pixelWidth`×`pixelHeight`.
    ///
    /// - `previous` is the ratio the card shows now, or nil while it has no picture (it shows a fallback shape).
    /// - Leaving the fallback takes the frame's ratio as is. Afterwards the card keeps `previous` while the frame's
    ///   ratio is within `jitterTolerance` of it, and takes the frame's ratio when it is not.
    /// - A frame with no area changes nothing.
    public static func stabilized(previous: Double?, pixelWidth: Int, pixelHeight: Int) -> Double? {
        guard pixelWidth > 0, pixelHeight > 0 else { return previous }
        let raw = Double(pixelWidth) / Double(pixelHeight)
        guard let previous, previous > 0, previous.isFinite else { return raw }
        return isJitter(raw, around: previous) ? previous : raw
    }

    /// Whether `ratio` differs from `reference` by no more than `jitterTolerance`, relative to `reference`.
    public static func isJitter(_ ratio: Double, around reference: Double) -> Bool {
        abs(ratio - reference) <= reference * jitterTolerance
    }
}

/// Decides when a frame of the front browser card can go straight to the live preview without touching the deck.
///
/// The front card's picture is drawn by `LiveVideoSink` on its own layer. Writing every one of its frames (up to
/// 30–60 per second) into the published deck as well rebuilt the whole preview stack in SwiftUI for each frame,
/// which made the cards behind it flicker. The app keeps the newest front frame aside instead, and writes it into the
/// deck only when the card leaves the front (`cachePlacement`).
public enum BrowserFrontFrame {
    /// What a frame can change on its card, as the deck shows it.
    public struct Metadata: Equatable, Sendable {
        public var title: String
        public var url: String?
        public var profile: String?
        public var tabId: Int?
        public var isBusy: Bool
        public var isInputBlocked: Bool
        public var isCompleted: Bool
        public var taskId: String?
        public var agentName: String?
        /// The card's stabilized aspect ratio (`BrowserPreviewAspect`).
        public var aspect: Double?

        public init(
            title: String,
            url: String? = nil,
            profile: String? = nil,
            tabId: Int? = nil,
            isBusy: Bool = false,
            isInputBlocked: Bool = false,
            isCompleted: Bool = false,
            taskId: String? = nil,
            agentName: String? = nil,
            aspect: Double? = nil
        ) {
            self.title = title
            self.url = url
            self.profile = profile
            self.tabId = tabId
            self.isBusy = isBusy
            self.isInputBlocked = isInputBlocked
            self.isCompleted = isCompleted
            self.taskId = taskId
            self.agentName = agentName
            self.aspect = aspect
        }
    }

    /// The card's metadata once a frame's is merged in, the way the app merges a card update: an empty or missing
    /// title, URL, profile, tab, task, agent name or aspect keeps the card's own; the flags always take the frame's.
    public static func merged(_ card: Metadata, with frame: Metadata) -> Metadata {
        var result = card
        if !frame.title.isEmpty { result.title = frame.title }
        if let url = frame.url, !url.isEmpty { result.url = url }
        if let profile = frame.profile { result.profile = profile }
        if let tabId = frame.tabId { result.tabId = tabId }
        result.isBusy = frame.isBusy
        result.isInputBlocked = frame.isInputBlocked
        result.isCompleted = frame.isCompleted
        if let taskId = frame.taskId, !taskId.isEmpty { result.taskId = taskId }
        if let agent = frame.agentName?.trimmingCharacters(in: .whitespacesAndNewlines), !agent.isEmpty {
            result.agentName = agent
        }
        if let aspect = frame.aspect { result.aspect = aspect }
        return result
    }

    /// Whether a frame can skip the deck: its card is in front of the deck for the same browser operation, already
    /// has a picture there, and the frame changes nothing else the deck shows.
    public static func canBypassDeck(isFrontOperation: Bool, cardHasPreview: Bool, card: Metadata, frame: Metadata) -> Bool {
        isFrontOperation && cardHasPreview && merged(card, with: frame) == card
    }

    /// What to do with the front frame kept aside for card `cardId` after the deck changed.
    public enum CachePlacement: Equatable, Sendable {
        /// The card is still in front: keep the frame aside.
        case keep
        /// The card moved back to `index`: write the frame into it and drop the copy aside.
        case flush(index: Int)
        /// The card left the deck: drop the frame.
        case discard
    }

    public static func cachePlacement(cardId: String, deckIds: [String]) -> CachePlacement {
        guard let index = deckIds.firstIndex(of: cardId) else { return .discard }
        return index == 0 ? .keep : .flush(index: index)
    }
}
