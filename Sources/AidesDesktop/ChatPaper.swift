import SwiftUI

/// The viewport owns one paper layer. Its inputs exclude the active window,
/// chat ID, streaming contents and scroll offset.
struct ChatPaper: View, Equatable {
    private let paper: Color
    private let ink: Color

    init(palette: DesktopPalette) {
        paper = palette.chat.color
        // Keep each theme's paper, with the original light/dark ink contrast.
        let dot = palette.chat.mix(palette.text, palette.dark ? 0.165 : 0.15)
        ink = dot.color.opacity(palette.increased ? 0.4 : 1)
    }

    var body: some View {
        Canvas(opaque: true) { context, size in
            let bounds = Path(CGRect(origin: .zero, size: size))
            context.fill(bounds, with: .color(paper))
            let scale = max(1, context.environment.displayScale)
            let step = (24 * scale).rounded() / scale
            // One antialiased path, anchored at the top left while resizing.
            var dots = Path()
            for y in stride(from: step * 2 / 3, to: size.height + 1, by: step) {
                for x in stride(from: step / 2, to: size.width + 1, by: step) {
                    dots.addEllipse(in: CGRect(x: x - 0.92, y: y - 0.92, width: 1.84, height: 1.84))
                }
            }
            context.fill(dots, with: .linearGradient(
                Gradient(colors: [ink, ink.opacity(0.4), ink.opacity(0.22), ink.opacity(0.4), ink]),
                startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)
            ))
            context.fill(bounds, with: .linearGradient(
                Gradient(colors: [paper.opacity(0), paper.opacity(0.92)]),
                startPoint: CGPoint(x: 0, y: size.height * 0.8), endPoint: CGPoint(x: 0, y: size.height)
            ))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
