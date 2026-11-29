import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import UseMacEngine

final class LivePreviewGeometryTests: XCTestCase {
    private let source = CGRect(x: 100, y: 50, width: 1600, height: 900)
    private let preview = CGSize(width: 280, height: 200)

    // MARK: Mapping

    func testDisplayedRectFitsAndCentersWideAndTallFrames() {
        let wide = LivePreviewGeometry.displayedRect(sourceSize: source.size, in: preview)
        XCTAssertEqual(wide, CGRect(x: 0, y: 21.25, width: 280, height: 157.5))

        let tall = LivePreviewGeometry.displayedRect(sourceSize: CGSize(width: 800, height: 1600), in: preview)
        XCTAssertEqual(tall, CGRect(x: 90, y: 0, width: 100, height: 200))

        XCTAssertEqual(LivePreviewGeometry.displayedRect(sourceSize: .zero, in: preview), .zero)
    }

    func testDisplayedRectFitsMatchingAspectRatio() {
        let shown = LivePreviewGeometry.displayedRect(
            sourceSize: CGSize(width: 1440, height: 900),
            in: CGSize(width: 280, height: 175)
        )
        XCTAssertEqual(shown.minX, 0, accuracy: 0.001)
        XCTAssertEqual(shown.minY, 0, accuracy: 0.001)
        XCTAssertEqual(shown.width, 280, accuracy: 0.001)
        XCTAssertEqual(shown.height, 175, accuracy: 0.001)
    }

    func testPointMapsToTheFullImageIncludingBothEdges() throws {
        let center = try XCTUnwrap(LivePreviewGeometry.previewPoint(CGPoint(x: 900, y: 500), sourceBounds: source, previewSize: preview))
        XCTAssertEqual(center, CGPoint(x: 140, y: 100))

        let topLeft = try XCTUnwrap(LivePreviewGeometry.previewPoint(CGPoint(x: 100, y: 50), sourceBounds: source, previewSize: preview))
        XCTAssertEqual(topLeft, CGPoint(x: 0, y: 21.25))

        let bottomRight = try XCTUnwrap(LivePreviewGeometry.previewPoint(CGPoint(x: 1700, y: 950), sourceBounds: source, previewSize: preview))
        XCTAssertEqual(bottomRight, CGPoint(x: 280, y: 178.75))
    }

    func testPointOutsideThePreviewedWindowIsDroppedUnlessItCanSnapToTheEdge() {
        XCTAssertNil(LivePreviewGeometry.previewPoint(CGPoint(x: 1800, y: 500), sourceBounds: source, previewSize: preview))
        XCTAssertNil(LivePreviewGeometry.previewPoint(CGPoint(x: 50, y: 500), sourceBounds: source, previewSize: preview))
        let nearTop = LivePreviewGeometry.previewPoint(
            CGPoint(x: 900, y: 40), sourceBounds: source, previewSize: preview, tolerance: 0.05
        )
        XCTAssertEqual(nearTop, CGPoint(x: 140, y: 21.25), "slack is admitted at the image edge, not in the margin")
    }

    func testCursorAndHighlightFollowTheCapturedAspectRatioWhenItDiffersFromLogicalBounds() throws {
        let frame = CGSize(width: 600, height: 1200)
        let point = try XCTUnwrap(LivePreviewGeometry.previewPoint(
            CGPoint(x: 500, y: 275), sourceBounds: source, previewSize: preview, frameSize: frame
        ))
        XCTAssertEqual(point, CGPoint(x: 115, y: 50))

        let rect = try XCTUnwrap(LivePreviewGeometry.previewRect(
            CGRect(x: 500, y: 275, width: 400, height: 225), sourceBounds: source, previewSize: preview, frameSize: frame
        ))
        XCTAssertEqual(rect, CGRect(x: 115, y: 50, width: 25, height: 50))
    }

    func testRectIsClippedToTheSourceAndNeverEntersTheMargins() throws {
        let bottomRight = try XCTUnwrap(LivePreviewGeometry.previewRect(
            CGRect(x: 1500, y: 850, width: 300, height: 200),
            sourceBounds: source,
            previewSize: preview
        ))
        XCTAssertEqual(bottomRight.minX, 245, accuracy: 0.001)
        XCTAssertEqual(bottomRight.maxX, 280, accuracy: 0.001)
        XCTAssertEqual(bottomRight.maxY, 178.75, accuracy: 0.001)
        XCTAssertEqual(bottomRight.height, 17.5, accuracy: 0.001)

        XCTAssertNil(LivePreviewGeometry.previewRect(
            CGRect(x: 2000, y: 500, width: 200, height: 100),
            sourceBounds: source,
            previewSize: preview
        ))
        // Zero-size element bounds (Chrome, clipped elements) still mark their position.
        XCTAssertNotNil(LivePreviewGeometry.previewRect(
            CGRect(x: 900, y: 500, width: 0, height: 0),
            sourceBounds: source,
            previewSize: preview
        ))
    }

    func testPreviewShowsOverlayOnlyForTheShownWindow() {
        // No identity: unchanged behavior.
        XCTAssertTrue(LivePreviewGeometry.previewShowsOverlay(
            overlayPid: nil, overlayWindowId: nil,
            sourceIsBrowserFrame: true, sourceIsWindow: true, sourcePid: nil, sourceWindowId: nil
        ))
        // Extension frames are in page coordinates.
        XCTAssertFalse(LivePreviewGeometry.previewShowsOverlay(
            overlayPid: 500, overlayWindowId: 11,
            sourceIsBrowserFrame: true, sourceIsWindow: true, sourcePid: 500, sourceWindowId: nil
        ))
        // A display stream maps every window.
        XCTAssertTrue(LivePreviewGeometry.previewShowsOverlay(
            overlayPid: 500, overlayWindowId: 11,
            sourceIsBrowserFrame: false, sourceIsWindow: false, sourcePid: nil, sourceWindowId: nil
        ))
        XCTAssertTrue(LivePreviewGeometry.previewShowsOverlay(
            overlayPid: 500, overlayWindowId: 11,
            sourceIsBrowserFrame: false, sourceIsWindow: true, sourcePid: 500, sourceWindowId: 11
        ))
        XCTAssertFalse(LivePreviewGeometry.previewShowsOverlay(
            overlayPid: 500, overlayWindowId: 11,
            sourceIsBrowserFrame: false, sourceIsWindow: true, sourcePid: 500, sourceWindowId: 10
        ))
        // Window unknown on one side: fall back to the app.
        XCTAssertTrue(LivePreviewGeometry.previewShowsOverlay(
            overlayPid: 500, overlayWindowId: nil,
            sourceIsBrowserFrame: false, sourceIsWindow: true, sourcePid: 500, sourceWindowId: 10
        ))
        XCTAssertFalse(LivePreviewGeometry.previewShowsOverlay(
            overlayPid: 500, overlayWindowId: 11,
            sourceIsBrowserFrame: false, sourceIsWindow: true, sourcePid: 600, sourceWindowId: nil
        ))
    }

    // MARK: Local vision size guard

    func testVisionRefusesTinyCaptures() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("usemac-vision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tiny = dir.appendingPathComponent("tiny.png")
        let fine = dir.appendingPathComponent("fine.png")
        try writePNG(width: 52, height: 20, to: tiny)
        try writePNG(width: 200, height: 64, to: fine)

        XCTAssertThrowsError(try LocalVisionEngine.validateImageSize(atPath: tiny.path)) { error in
            XCTAssertEqual(error as? LocalVisionError, .captureTooSmall(width: 52, height: 20))
            XCTAssertTrue(error.localizedDescription.hasPrefix("CAPTURE_TOO_SMALL:"))
        }
        XCTAssertNoThrow(try LocalVisionEngine.validateImageSize(atPath: fine.path))
        // Unreadable files are left to the normal error paths.
        XCTAssertNoThrow(try LocalVisionEngine.validateImageSize(atPath: dir.appendingPathComponent("missing.png").path))
    }

    func testVisionQueryAnswersWithTheRefusalForTinyCaptures() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("usemac-vision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tiny = dir.appendingPathComponent("tiny.png")
        try writePNG(width: 52, height: 20, to: tiny)

        let result = await LocalVisionEngine().query(
            mode: "verify",
            query: "Is the order saved?",
            imagePath: tiny.path,
            viewportWidth: 52,
            viewportHeight: 20
        )
        XCTAssertTrue(result.answer.hasPrefix(LocalVisionEngine.captureTooSmallPrefix))
        XCTAssertEqual(result.verified, false)
        XCTAssertTrue(result.detections.isEmpty)
    }

    private func writePNG(width: Int, height: Int, to url: URL) throws {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }
}
