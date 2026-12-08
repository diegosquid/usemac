import AppKit
import QuartzCore
import SwiftUI

/// Frames are ordered front to back. Right-aligning their staggered edges keeps the active
/// tab at the bottom right even when a background tab has a wider viewport.
struct BrowserPreviewStackLayout {
    static let referenceAspect: CGFloat = 800.0 / 370
    static let visibleLimit = 3

    let frames: [CGRect]
    let size: CGSize

    init(aspects: [CGFloat], height: CGFloat, maxWidth: CGFloat) {
        let cards = aspects.prefix(Self.visibleLimit)
        let xStepPerHeight: CGFloat = 56.0 / 370
        let widthPerHeight = cards.enumerated().map { index, aspect in
            aspect + CGFloat(index) * xStepPerHeight
        }.max() ?? 0
        // Scale the whole stack together when even one viewport would exceed the screen.
        let cardHeight = widthPerHeight > 0 ? min(height, maxWidth / widthPerHeight) : height
        let stepX = cardHeight * xStepPerHeight
        let stepY = cardHeight * 44 / 370
        let depth = max(0, cards.count - 1)
        let totalWidth = cardHeight * widthPerHeight
        size = CGSize(width: totalWidth, height: cardHeight + CGFloat(depth) * stepY)
        frames = cards.enumerated().map { index, aspect in
            let width = cardHeight * aspect
            return CGRect(x: totalWidth - CGFloat(index) * stepX - width, y: CGFloat(depth - index) * stepY,
                          width: width, height: cardHeight)
        }
    }
}

extension HUDSessionCard {
    /// The card's shape in the stack. Steady across frames of one viewport at different resolutions
    /// (`stablePreviewAspect`), so neither the stack nor the panel moves when the capture source changes.
    var previewAspect: CGFloat {
        if let stablePreviewAspect { return stablePreviewAspect }
        if let bounds = sourceBounds, bounds.width > 0, bounds.height > 0 {
            return CGFloat(bounds.width / bounds.height)
        }
        return BrowserPreviewStackLayout.referenceAspect
    }

    static func stackedTabs(in deck: [HUDSessionCard]) -> [HUDSessionCard] {
        guard let front = deck.first, front.browserOperation != nil, !front.isWaitingForHuman else { return [] }
        return Array(deck.lazy.filter { $0.browserOperation != nil && !$0.isWaitingForHuman }
            .prefix(BrowserPreviewStackLayout.visibleLimit))
    }
}

/// A tab behind the front one, drawn by Core Animation like the front card's video (LiveVideoContainerView).
/// SwiftUI's `Image` draws through a layer with plain linear filtering and no mipmaps: shrinking a full Retina
/// screenshot about five times turned text and hairlines into dotted, jagged pixels that shimmered with each frame.
/// Trilinear filtering samples the mipmaps instead.
private final class BackTabPictureView: NSView {
    /// Name of the picture's layer, for tools that inspect the preview's layer tree.
    static let pictureLayerName = "usemac.backTabPicture"

    private let pictureLayer = CALayer()

    var image: CGImage? {
        didSet {
            guard image !== oldValue else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pictureLayer.contents = image
            CATransaction.commit()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // AppKit sets a layer-backed view's own layer's masksToBounds from clipsToBounds.
        clipsToBounds = true

        let containerLayer = CALayer()
        containerLayer.masksToBounds = true
        containerLayer.cornerCurve = .continuous
        containerLayer.cornerRadius = 10
        layer = containerLayer

        pictureLayer.name = Self.pictureLayerName
        // The card is sized from the steady aspect ratio, which may differ from this frame's own by up to
        // BrowserPreviewAspect.jitterTolerance: filling (and cropping that sliver) never leaves a gap at an edge.
        pictureLayer.contentsGravity = .resizeAspectFill
        pictureLayer.minificationFilter = .trilinear
        pictureLayer.magnificationFilter = .trilinear
        // Rounded on its own too: AppKit owns the container layer's properties and may reset them.
        pictureLayer.cornerCurve = .continuous
        pictureLayer.cornerRadius = 10
        pictureLayer.masksToBounds = true
        containerLayer.addSublayer(pictureLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Clicks go to the SwiftUI button around the picture; a drag anywhere still moves the panel.
        nil
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pictureLayer.frame = bounds
        CATransaction.commit()
    }
}

private struct BackTabPicture: NSViewRepresentable {
    let image: CGImage?

    func makeNSView(context: Context) -> BackTabPictureView {
        let view = BackTabPictureView()
        view.image = image
        return view
    }

    func updateNSView(_ nsView: BackTabPictureView, context: Context) {
        nsView.image = image
    }
}

private struct ExposedTabShape: Shape {
    let frame: CGRect
    let nearerFrames: ArraySlice<CGRect>

    func path(in rect: CGRect) -> Path {
        nearerFrames.reduce(Path(roundedRect: rect, cornerRadius: 10)) { exposed, nearer in
            exposed.subtracting(Path(nearer.offsetBy(dx: -frame.minX, dy: -frame.minY)))
        }
    }
}

struct BrowserPreviewStack<Front: View>: View {
    let tabs: [HUDSessionCard]
    let height: CGFloat
    let alignment: Alignment
    let select: (String) -> Void
    @ViewBuilder let front: () -> Front

    var body: some View {
        GeometryReader { geo in
            let layout = BrowserPreviewStackLayout(aspects: tabs.map(\.previewAspect),
                                                   height: height, maxWidth: geo.size.width)
            ZStack(alignment: .topLeading) {
                ForEach(Array(tabs.enumerated().reversed()), id: \.element.id) { index, tab in
                    let rect = layout.frames[index]
                    Group {
                        if index == 0 {
                            front()
                        } else {
                            Button {
                                select(tab.id)
                            } label: {
                                BackTabPicture(image: tab.previewImage)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .modifier(PreviewWindowFinish(showsVideo: false, edgeToEdge: true))
                                    .contentShape(ExposedTabShape(frame: rect, nearerFrames: layout.frames[..<index]))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text(verbatim: tab.title))
                        }
                    }
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                }
            }
            .frame(width: layout.size.width, height: layout.size.height)
            .frame(maxWidth: .infinity, alignment: alignment)
        }
    }
}
