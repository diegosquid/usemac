import CoreGraphics
import XCTest
import UseMacProtocol
@testable import UseMacEngine

final class HUDPlacementTests: XCTestCase {
    // A 1440×900 screen area, Cocoa coordinates (origin at the bottom left).
    private let area = CGRect(x: 14, y: 14, width: 1412, height: 832)
    private let size = CGSize(width: 373, height: 183)

    func testNoOffsetSitsInTheCorner() {
        let frame = HUDPlacement.frame(corner: .bottomTrailing, offset: .zero, size: size, in: area)
        XCTAssertEqual(frame.maxX, area.maxX)
        XCTAssertEqual(frame.minY, area.minY)
        let top = HUDPlacement.frame(corner: .topLeading, offset: .zero, size: size, in: area)
        XCTAssertEqual(top.minX, area.minX)
        XCTAssertEqual(top.maxY, area.maxY)
    }

    func testDropStaysWhereItWasDropped() {
        let dropped = CGRect(x: 900, y: 300, width: size.width, height: size.height)
        let anchor = HUDPlacement.anchor(for: dropped, in: area)
        XCTAssertEqual(anchor.corner, .bottomTrailing)
        let frame = HUDPlacement.frame(corner: anchor.corner, offset: anchor.offset, size: size, in: area)
        XCTAssertEqual(frame.origin.x, dropped.origin.x, accuracy: 1)
        XCTAssertEqual(frame.origin.y, dropped.origin.y, accuracy: 1)
    }

    func testDropInTheTopLeftAnchorsThere() {
        let dropped = CGRect(x: 200, y: 600, width: size.width, height: size.height)
        let anchor = HUDPlacement.anchor(for: dropped, in: area)
        XCTAssertEqual(anchor.corner, .topLeading)
        XCTAssertEqual(anchor.offset.width, 186)
        XCTAssertEqual(anchor.offset.height, area.maxY - dropped.maxY)
    }

    func testDropNearACornerSnapsToIt() {
        let dropped = CGRect(x: area.maxX - size.width - 10, y: area.minY + 15, width: size.width, height: size.height)
        let anchor = HUDPlacement.anchor(for: dropped, in: area)
        XCTAssertEqual(anchor.corner, .bottomTrailing)
        XCTAssertEqual(anchor.offset, .zero)
    }

    func testDropPartlyOffScreenComesBackInside() {
        let dropped = CGRect(x: area.maxX - 100, y: -80, width: size.width, height: size.height)
        let anchor = HUDPlacement.anchor(for: dropped, in: area)
        let frame = HUDPlacement.frame(corner: anchor.corner, offset: anchor.offset, size: size, in: area)
        XCTAssertTrue(area.contains(frame))
    }

    func testAGrowingPreviewGrowsAwayFromItsCornerAndStaysOnScreen() {
        let offset = CGSize(width: 300, height: 120)
        let small = HUDPlacement.frame(corner: .bottomTrailing, offset: offset, size: size, in: area)
        let wide = HUDPlacement.frame(corner: .bottomTrailing, offset: offset,
                                      size: CGSize(width: 900, height: 183), in: area)
        XCTAssertEqual(wide.maxX, small.maxX)
        XCTAssertEqual(wide.minY, small.minY)
        let huge = HUDPlacement.frame(corner: .bottomTrailing, offset: offset,
                                      size: CGSize(width: 1300, height: 183), in: area)
        XCTAssertGreaterThanOrEqual(huge.minX, area.minX)
        XCTAssertLessThanOrEqual(huge.maxX, area.maxX)
    }
}
