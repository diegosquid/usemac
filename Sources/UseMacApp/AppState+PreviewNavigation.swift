extension AppState {
    func showNextPreviewTarget() {
        guard isHUDVisible, !isHandoffPreviewPrivate, hudDeck.count > 1, let front = hudDeck.first else { return }
        hudDeck = Array(hudDeck.dropFirst()) + [front]
        clearOverlay()
        videoSink.reset()
        syncFrontCardToUI()
    }
}
