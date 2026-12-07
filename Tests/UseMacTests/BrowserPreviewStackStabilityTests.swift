import XCTest
@testable import UseMacEngine

final class BrowserPreviewStackStabilityTests: XCTestCase {
    /// One tab's viewport as the extension sends it: screencast, full Retina screenshot, observe/act screenshot.
    private let screencast = (width: 960, height: 447)
    private let retina = (width: 3400, height: 1584)
    private let observe = (width: 1280, height: 597)

    private func stabilized(_ previous: Double?, _ size: (width: Int, height: Int)) -> Double? {
        BrowserPreviewAspect.stabilized(previous: previous, pixelWidth: size.width, pixelHeight: size.height)
    }

    // MARK: Aspect ratio across captures of one viewport

    func testCapturesOfOneViewportHaveDifferentExactRatios() {
        // The jitter being fixed: the exact ratios differ, so comparing them broke removeDuplicates() in the panel.
        XCTAssertNotEqual(960.0 / 447, 3400.0 / 1584)
        XCTAssertNotEqual(960.0 / 447, 1280.0 / 597)
    }

    func testScreencastRetinaAndObserveFramesKeepTheFirstRatio() {
        let first = stabilized(nil, screencast)
        XCTAssertEqual(first, 960.0 / 447)
        var shown = first
        for size in [retina, observe, screencast, retina, observe, retina] {
            shown = stabilized(shown, size)
            XCTAssertEqual(shown, first, "a \(size.width)×\(size.height) frame moved the card")
        }
    }

    func testRetinaFirstThenScreencastKeepsTheRetinaRatio() {
        let first = stabilized(nil, retina)
        XCTAssertEqual(stabilized(first, screencast), first)
        XCTAssertEqual(stabilized(first, observe), first)
    }

    func testLeavingTheFallbackTakesTheFrameRatioAtOnce() {
        XCTAssertEqual(stabilized(nil, (width: 1280, height: 800)), 1.6)
        XCTAssertEqual(stabilized(nil, (width: 800, height: 1200)), 800.0 / 1200)
    }

    func testRealResizeShowsAtOnce() {
        let wide = stabilized(nil, screencast)
        // The user made the window taller: 960×447 → 960×600.
        XCTAssertEqual(stabilized(wide, (width: 960, height: 600)), 1.6)
        // And narrower: a portrait tab.
        XCTAssertEqual(stabilized(wide, (width: 600, height: 960)), 0.625)
    }

    func testAfterAResizeTheNewViewportIsSteadyToo() {
        var shown = stabilized(nil, screencast)
        shown = stabilized(shown, (width: 960, height: 600))
        XCTAssertEqual(shown, 1.6)
        for size in [(width: 2560, height: 1600), (width: 1280, height: 799), (width: 961, height: 600)] {
            shown = stabilized(shown, size)
            XCTAssertEqual(shown, 1.6)
        }
    }

    func testSlowDragResizeCatchesUpOnceItPassesTheTolerance() {
        // Each step is under the tolerance, but every frame is compared with the ratio shown, so the drift adds up.
        let start = 1.6
        var shown: Double? = start
        var height = 800
        var updated = false
        for _ in 0..<10 {
            height -= 4
            let next = stabilized(shown, (width: 1280, height: height))
            if next != start {
                updated = true
                XCTAssertEqual(next, 1280.0 / Double(height))
                break
            }
            shown = next
        }
        XCTAssertTrue(updated, "a resize that adds up past the tolerance must show")
    }

    func testToleranceBoundary() {
        let reference = 2.0
        let inside = reference * (1 + BrowserPreviewAspect.jitterTolerance * 0.99)
        let outside = reference * (1 + BrowserPreviewAspect.jitterTolerance * 1.01)
        XCTAssertTrue(BrowserPreviewAspect.isJitter(inside, around: reference))
        XCTAssertFalse(BrowserPreviewAspect.isJitter(outside, around: reference))
        XCTAssertTrue(BrowserPreviewAspect.isJitter(reference * (1 - BrowserPreviewAspect.jitterTolerance * 0.99), around: reference))
        XCTAssertFalse(BrowserPreviewAspect.isJitter(reference * (1 - BrowserPreviewAspect.jitterTolerance * 1.01), around: reference))
    }

    func testFrameWithoutAreaChangesNothing() {
        XCTAssertEqual(stabilized(2.0, (width: 0, height: 447)), 2.0)
        XCTAssertEqual(stabilized(2.0, (width: 960, height: 0)), 2.0)
        XCTAssertNil(stabilized(nil, (width: 0, height: 0)))
    }

    func testInvalidPreviousRatioIsTreatedAsFallback() {
        XCTAssertEqual(stabilized(0, screencast), 960.0 / 447)
        XCTAssertEqual(stabilized(.infinity, screencast), 960.0 / 447)
    }

    // MARK: Front frames that skip the deck

    private let card = BrowserFrontFrame.Metadata(
        title: "Search Console", url: "https://search.google.com/search-console", profile: "Work", tabId: 42,
        isBusy: true, isInputBlocked: false, isCompleted: false, taskId: "task-1", agentName: "Claude",
        aspect: 960.0 / 447
    )

    private func frame(_ change: (inout BrowserFrontFrame.Metadata) -> Void = { _ in }) -> BrowserFrontFrame.Metadata {
        var frame = card
        change(&frame)
        return frame
    }

    private func bypasses(_ frame: BrowserFrontFrame.Metadata, isFront: Bool = true, hasPreview: Bool = true) -> Bool {
        BrowserFrontFrame.canBypassDeck(isFrontOperation: isFront, cardHasPreview: hasPreview, card: card, frame: frame)
    }

    func testUnchangedFrontFrameSkipsTheDeck() {
        XCTAssertTrue(bypasses(frame()))
    }

    func testJitteryFrontFramesKeepSkippingTheDeck() {
        // The aspect the app passes is the stabilized one, so a Retina screenshot between screencast frames is no change.
        for size in [retina, observe, screencast] {
            let aspect = BrowserPreviewAspect.stabilized(previous: card.aspect, pixelWidth: size.width, pixelHeight: size.height)
            XCTAssertTrue(bypasses(frame { $0.aspect = aspect }))
        }
    }

    func testResizedFrontFrameGoesThroughTheDeck() {
        let aspect = BrowserPreviewAspect.stabilized(previous: card.aspect, pixelWidth: 960, pixelHeight: 600)
        XCTAssertFalse(bypasses(frame { $0.aspect = aspect }))
    }

    func testVisibleChangesGoThroughTheDeck() {
        XCTAssertFalse(bypasses(frame { $0.title = "Performance" }))
        XCTAssertFalse(bypasses(frame { $0.url = "https://example.com" }))
        XCTAssertFalse(bypasses(frame { $0.profile = "Personal" }))
        XCTAssertFalse(bypasses(frame { $0.tabId = 43 }))
        XCTAssertFalse(bypasses(frame { $0.isBusy = false }))
        XCTAssertFalse(bypasses(frame { $0.isInputBlocked = true }))
        XCTAssertFalse(bypasses(frame { $0.isCompleted = true }))
        XCTAssertFalse(bypasses(frame { $0.taskId = "task-2" }))
        XCTAssertFalse(bypasses(frame { $0.agentName = "Codex" }))
    }

    func testValuesTheDeckWouldKeepAreNoChange() {
        // A card update keeps the card's own title, URL, task and agent when the frame's are empty or missing.
        XCTAssertTrue(bypasses(frame { $0.title = "" }))
        XCTAssertTrue(bypasses(frame { $0.url = nil }))
        XCTAssertTrue(bypasses(frame { $0.url = "" }))
        XCTAssertTrue(bypasses(frame { $0.profile = nil }))
        XCTAssertTrue(bypasses(frame { $0.tabId = nil }))
        XCTAssertTrue(bypasses(frame { $0.taskId = nil }))
        XCTAssertTrue(bypasses(frame { $0.taskId = "" }))
        XCTAssertTrue(bypasses(frame { $0.agentName = nil }))
        XCTAssertTrue(bypasses(frame { $0.agentName = "  Claude \n" }))
        XCTAssertTrue(bypasses(frame { $0.aspect = nil }))
    }

    func testBackgroundTabFramesAlwaysGoThroughTheDeck() {
        XCTAssertFalse(bypasses(frame(), isFront: false))
    }

    func testFrontCardWithoutAPictureTakesItsFirstFrameInTheDeck() {
        XCTAssertFalse(bypasses(frame(), hasPreview: false))
    }

    func testMergeMatchesTheCardUpdate() {
        let merged = BrowserFrontFrame.merged(card, with: frame {
            $0.title = ""
            $0.url = "https://example.com"
            $0.isBusy = false
            $0.isCompleted = true
            $0.taskId = ""
            $0.agentName = " Codex "
        })
        XCTAssertEqual(merged.title, "Search Console")
        XCTAssertEqual(merged.url, "https://example.com")
        XCTAssertFalse(merged.isBusy)
        XCTAssertTrue(merged.isCompleted)
        XCTAssertEqual(merged.taskId, "task-1")
        XCTAssertEqual(merged.agentName, "Codex")
        XCTAssertEqual(merged.aspect, card.aspect)
    }

    // MARK: The front frame kept aside

    func testFrameStaysAsideWhileItsCardIsInFront() {
        XCTAssertEqual(BrowserFrontFrame.cachePlacement(cardId: "a", deckIds: ["a", "b", "c"]), .keep)
    }

    func testFrameGoesIntoItsCardWhenTheCardMovesBack() {
        // showPreviewTarget rotates the deck: [a, b, c] → [c, a, b].
        XCTAssertEqual(BrowserFrontFrame.cachePlacement(cardId: "a", deckIds: ["c", "a", "b"]), .flush(index: 1))
        XCTAssertEqual(BrowserFrontFrame.cachePlacement(cardId: "a", deckIds: ["b", "c", "a"]), .flush(index: 2))
        // A handoff card inserted in front.
        XCTAssertEqual(BrowserFrontFrame.cachePlacement(cardId: "a", deckIds: ["handoff:1", "a"]), .flush(index: 1))
    }

    func testFrameIsDroppedWhenItsCardLeavesTheDeck() {
        XCTAssertEqual(BrowserFrontFrame.cachePlacement(cardId: "a", deckIds: ["b", "c"]), .discard)
        XCTAssertEqual(BrowserFrontFrame.cachePlacement(cardId: "a", deckIds: []), .discard)
    }
}
