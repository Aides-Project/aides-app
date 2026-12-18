import SwiftUI

/// The workspace viewport owns this layer. It has no dependencies on the
/// scroll offset, the current chat, or streaming updates to individual rows.
struct ChatPaper: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var scale

    var body: some View {
        let dark = scheme == .dark
        let paper = dark ? Color(red: 17/255, green: 17/255, blue: 18/255)
                         : Color(red: 250/255, green: 250/255, blue: 249/255)
        let dot = dark ? Color(red: 53/255, green: 53/255, blue: 56/255)
                       : Color(red: 217/255, green: 217/255, blue: 215/255)
        let ink = dot.opacity(contrast == .increased ? 0.4 : 1)
        let step = (24 * scale).rounded() / scale
        Canvas(opaque: true) { context, size in
            let bounds = Path(CGRect(origin: .zero, size: size))
            context.fill(bounds, with: .color(paper))
            // A single antialiased path approximates the 0.82–1 pt radial
            // dots, pinned to the top left even as the sidebar is resized.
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
