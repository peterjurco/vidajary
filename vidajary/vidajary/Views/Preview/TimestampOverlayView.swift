import SwiftUI

/// Draws the timestamp over a player that shows a video of `renderSize` aspect-fitted
/// into this view's bounds, matching the look of the exported overlay.
struct TimestampOverlayView: View {
    let text: String?
    let renderSize: CGSize
    let position: TimestampPosition

    var body: some View {
        GeometryReader { geo in
            if let text, renderSize.width > 0, renderSize.height > 0 {
                let scale = min(geo.size.width / renderSize.width, geo.size.height / renderSize.height)
                let videoSize = CGSize(width: renderSize.width * scale, height: renderSize.height * scale)
                let fontSize = TimestampStyle.fontSize(for: renderSize) * scale
                let margin = TimestampStyle.margin(for: renderSize) * scale

                Text(text)
                    .font(.system(size: fontSize, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.75), radius: fontSize * 0.12, y: fontSize * 0.04)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(margin)
                    .frame(
                        width: videoSize.width,
                        height: videoSize.height,
                        alignment: alignment
                    )
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
        }
        .allowsHitTesting(false)
    }

    private var alignment: Alignment {
        switch position {
        case .bottomRight: return .bottomTrailing
        case .bottomLeft: return .bottomLeading
        case .topRight: return .topTrailing
        case .topLeft: return .topLeading
        }
    }
}
