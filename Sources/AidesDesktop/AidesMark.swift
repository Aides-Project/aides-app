import SwiftUI

/// The foreground group of scripts/macos/Resources/AppIcon.svg, including
/// its 5-unit vertical translation. Both sizes share the same 72-unit crop.
struct AidesMark: Shape {
    var layoutDirectionBehavior: LayoutDirectionBehavior { .fixed }

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 72
        guard scale > 0 else { return Path() }
        var line = Path()
        line.move(to: CGPoint(x: 32, y: 42))
        line.addLine(to: CGPoint(x: 32, y: 55))
        line.addArc(center: CGPoint(x: 48, y: 55), radius: 16,
                    startAngle: .degrees(180), endAngle: .zero, clockwise: true)
        line.addLine(to: CGPoint(x: 64, y: 32))
        var mark = line.strokedPath(StrokeStyle(lineWidth: 5.5, lineCap: .round))
        mark.addEllipse(in: CGRect(x: 26.5, y: 22.5, width: 11, height: 11))
        mark.addEllipse(in: CGRect(x: 58.5, y: 12.5, width: 11, height: 11))
        return mark.applying(CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                               tx: rect.midX - 48 * scale, ty: rect.midY - 43 * scale))
    }
}
