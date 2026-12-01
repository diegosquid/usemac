import CoreGraphics

extension AppState {
    var previewHeight: CGFloat { isHUDLarge ? 240 : 155 }

    func showNextPreviewTarget() {
        guard let next = hudDeck.dropFirst().first else { return }
        showPreviewTarget(id: next.id)
    }

    func showPreviewTarget(id: String) {
        guard isHUDVisible, !isHandoffPreviewPrivate,
              let index = hudDeck.firstIndex(where: { $0.id == id }), index > 0 else { return }
        hudDeck = Array(hudDeck[index...]) + hudDeck[..<index]
        clearOverlay()
        videoSink.reset()
        syncFrontCardToUI()
    }
}
