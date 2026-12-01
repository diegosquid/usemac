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
    var previewAspect: CGFloat {
        if let image = previewImage { return CGFloat(image.width) / CGFloat(image.height) }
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
                                ZStack {
                                    if let image = tab.previewImage {
                                        Image(decorative: image, scale: 1)
                                            .resizable()
                                            .scaledToFit()
                                    }
                                }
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
