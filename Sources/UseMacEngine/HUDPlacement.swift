import CoreGraphics
import UseMacProtocol

/// Where the live preview sits on screen. The preview stays where the user drops it: it is kept as a corner plus an
/// inward offset from that corner, so it grows away from the nearest screen edges when more tabs stack up.
/// All rects use Cocoa screen coordinates (origin at the bottom left).
public enum HUDPlacement {
    /// A drop this close to a corner's own spot snaps to it.
    public static let snapDistance: CGFloat = 24

    /// The frame of a preview of `size` placed `offset` inward from `corner` of `area`, kept inside `area`.
    public static func frame(corner: HUDCorner, offset: CGSize, size: CGSize, in area: CGRect) -> CGRect {
        let trailing = corner == .topTrailing || corner == .bottomTrailing
        let bottom = corner == .bottomLeading || corner == .bottomTrailing
        let x = trailing ? area.maxX - offset.width - size.width : area.minX + offset.width
        let y = bottom ? area.minY + offset.height : area.maxY - offset.height - size.height
        return CGRect(origin: clamped(CGPoint(x: x, y: y), size: size, in: area), size: size)
    }

    /// The corner and offset that keep a preview dropped at `frame` where it is (moved back inside `area` if needed).
    public static func anchor(for frame: CGRect, in area: CGRect) -> (corner: HUDCorner, offset: CGSize) {
        let origin = clamped(frame.origin, size: frame.size, in: area)
        let rect = CGRect(origin: origin, size: frame.size)
        let trailing = rect.midX > area.midX
        let bottom = rect.midY < area.midY
        let corner: HUDCorner = switch (bottom, trailing) {
        case (true, true): .bottomTrailing
        case (true, false): .bottomLeading
        case (false, true): .topTrailing
        case (false, false): .topLeading
        }
        var dx = trailing ? area.maxX - rect.maxX : rect.minX - area.minX
        var dy = bottom ? rect.minY - area.minY : area.maxY - rect.maxY
        dx = max(0, dx)
        dy = max(0, dy)
        if dx < snapDistance { dx = 0 }
        if dy < snapDistance { dy = 0 }
        return (corner, CGSize(width: dx.rounded(), height: dy.rounded()))
    }

    private static func clamped(_ origin: CGPoint, size: CGSize, in area: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(origin.x, area.minX), max(area.minX, area.maxX - size.width)),
            y: min(max(origin.y, area.minY), max(area.minY, area.maxY - size.height))
        )
    }
}
