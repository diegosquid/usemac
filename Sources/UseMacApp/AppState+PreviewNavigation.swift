import CoreGraphics
import UseMacEngine
import UseMacProtocol

/// The newest frame of the front browser card, kept outside the published deck (`AppState.frontFrame`).
struct FrontBrowserFrame {
    let cardId: String
    let image: CGImage
    let sourceBounds: ScreenRect
}

extension AppState {
    var previewHeight: CGFloat { isHUDLarge ? 200 : 155 }

    func showNextPreviewTarget() {
        guard let next = hudDeck.dropFirst().first else { return }
        showPreviewTarget(id: next.id)
    }

    func showPreviewTarget(id: String) {
        guard isHUDVisible, !isHandoffPreviewPrivate,
              let index = hudDeck.firstIndex(where: { $0.id == id }), index > 0 else { return }
        // The card leaving the front takes its newest frame along (`settleFrontFrame`, run by the deck's didSet).
        hudDeck = Array(hudDeck[index...]) + hudDeck[..<index]
        clearOverlay()
        videoSink.reset()
        syncFrontCardToUI()
    }

    /// The picture the front card shows now: the frame kept aside for it when there is one, else its own.
    var frontCardPicture: (image: CGImage, sourceBounds: ScreenRect?)? {
        guard let front = hudDeck.first else { return nil }
        if let frontFrame, frontFrame.cardId == front.id {
            return (frontFrame.image, frontFrame.sourceBounds)
        }
        return front.previewImage.map { ($0, front.sourceBounds) }
    }

    /// Runs after every change of the deck, whatever moved its cards: the frame kept aside stays while its card is in
    /// front, goes into the card when the card moved back (so the card behind shows its newest picture), and is
    /// dropped when the card left the deck.
    func settleFrontFrame() {
        guard let frame = frontFrame else { return }
        switch BrowserFrontFrame.cachePlacement(cardId: frame.cardId, deckIds: hudDeck.map(\.id)) {
        case .keep:
            return
        case .flush(let index):
            // Cleared first: writing the card runs the deck's didSet again, which then finds nothing to settle.
            frontFrame = nil
            var card = hudDeck[index]
            guard !card.isWaitingForHuman else { return }
            card.previewImage = frame.image
            card.sourceBounds = frame.sourceBounds
            hudDeck[index] = card
        case .discard:
            frontFrame = nil
        }
    }

    /// Drops the front frame kept aside. Every privacy boundary (hide, stop, handoff, dismissal) calls it before it
    /// changes the deck, so that frame never reaches a card or the preview afterwards.
    func discardFrontFrame() {
        frontFrame = nil
    }
}

extension HUDSessionCard {
    /// What a browser frame can change on this card (BrowserFrontFrame).
    var frontFrameMetadata: BrowserFrontFrame.Metadata {
        BrowserFrontFrame.Metadata(
            title: title, url: browserUrl, profile: browserProfile, tabId: browserTabId, isBusy: isBusy,
            isInputBlocked: isBrowserInputBlocked, isCompleted: isCompleted, taskId: taskId, agentName: agentName,
            aspect: stablePreviewAspect.map(Double.init)
        )
    }
}
