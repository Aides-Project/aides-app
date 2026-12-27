import AppKit
import SwiftUI

struct MermaidGraphic: View {
    let layout: MermaidLayout
    var scale: CGFloat = 1
    var viewport: CGSize?
    var translation: CGSize = .zero
    @Environment(\.desktopPalette) private var palette

    private var paper: Color { palette.surface.color }
    private var stroke: Color { palette.secondary.color }

    var body: some View {
        Canvas { context, _ in
            context.translateBy(x: translation.width, y: translation.height)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: layout.origin.x, y: layout.origin.y)
            for group in layout.groups {
                let path = Path(roundedRect: group.rect, cornerRadius: 14)
                context.fill(path, with: .color(palette.shade.color))
                context.stroke(path, with: .color(stroke.opacity(0.7)), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            }
            for link in layout.links {
                var path = Path()
                path.addLines(link.points)
                context.stroke(path, with: .color(stroke), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round,
                                                                            dash: link.dashed ? [5, 4] : []))
                if link.startArrow { arrow(link.points[0], from: link.points[1], in: &context) }
                if link.endArrow {
                    let n = link.points.count
                    arrow(link.points[n - 1], from: link.points[n - 2], in: &context)
                }
            }
            // Sequence lifelines run behind loop/branch headings.
            for group in layout.groups {
                let point = CGPoint(x: group.rect.midX, y: group.rect.minY + 10 + group.title.size.height / 2)
                let box = CGRect(x: point.x - group.title.size.width / 2, y: group.rect.minY + 10,
                                 width: group.title.size.width, height: group.title.size.height)
                context.fill(Path(box), with: .color(palette.shade.color))
                title(group.title, at: point, in: &context)
            }
            for link in layout.links {
                if let label = link.label {
                    let box = CGRect(x: link.center.x - label.size.width / 2, y: link.center.y - label.size.height / 2,
                                     width: label.size.width, height: label.size.height)
                    context.fill(Path(roundedRect: box.insetBy(dx: -3, dy: -1), cornerRadius: 5), with: .color(paper))
                    title(label, at: link.center, in: &context)
                }
            }
            for (i, node) in layout.nodes.enumerated() {
                let model = layout.diagram.nodes[i]
                let rect = node.rect
                var path = Path()
                switch model.shape {
                case .circle: path.addEllipse(in: rect)
                case .decision:
                    path.move(to: CGPoint(x: rect.midX, y: rect.minY))
                    path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
                    path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
                    path.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
                    path.closeSubpath()
                case .rectangle, .rounded:
                    path = Path(roundedRect: rect, cornerRadius: model.shape == .rounded ? rect.height / 2 : 9)
                }
                let endpoint = layout.simplePath?.last == i
                let fill = endpoint ? palette.text.color : palette.bubble.background
                context.fill(path, with: .color(fill))
                if layout.simplePath == nil || palette.increased {
                    context.stroke(path, with: .color(palette.focus), lineWidth: 1.6)
                }
                var point = CGPoint(x: rect.midX, y: rect.midY)
                if let icon = model.icon {
                    let symbol = switch icon {
                    case "database": "cylinder"
                    case "disk": "externaldrive"
                    case "cloud": "cloud"
                    case "internet": "globe"
                    default: "server.rack"
                    }
                    let image = Image(systemName: symbol).resizable()
                    context.draw(image, in: CGRect(x: rect.midX - 9, y: rect.minY + 10, width: 18, height: 18))
                    point.y += 12
                }
                title(node.title, at: point, inverted: endpoint, in: &context)
            }
        }
        .frame(width: viewport?.width ?? layout.size.width * scale, height: viewport?.height ?? layout.size.height * scale)
        .background(paper)
    }

    private func title(_ label: MermaidLayout.Label, at point: CGPoint, inverted: Bool = false,
                       in context: inout GraphicsContext) {
        let text = Text(verbatim: label.text)
            .font(.system(size: label.font, weight: .medium)).foregroundColor(inverted ? paper : palette.text.color)
        context.draw(text, at: point)
    }

    private func arrow(_ tip: CGPoint, from start: CGPoint, in context: inout GraphicsContext) {
        let angle = atan2(tip.y - start.y, tip.x - start.x)
        var path = Path()
        let spread = layout.simplePath == nil ? 0.44 : 0.78
        func wing(_ offset: Double) -> CGPoint {
            CGPoint(x: tip.x - 10 * cos(angle + offset), y: tip.y - 10 * sin(angle + offset))
        }
        path.addLines([wing(-spread), tip, wing(spread)])
        if layout.simplePath != nil {
            context.stroke(path, with: .color(stroke), style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
        } else {
            path.closeSubpath()
            context.fill(path, with: .color(stroke))
        }
    }

    /// Always export the full diagram, independent of viewport and zoom.
    static func png(_ layout: MermaidLayout, scheme: ColorScheme,
                    accent: DesktopAccent = DesktopAccent(theme: .sunlitIsle)) -> Data? {
        let scale = min(2, 4096 / max(layout.size.width, layout.size.height))
        let graphic = MermaidGraphic(layout: layout, scale: scale)
            .environment(\.colorScheme, scheme)
            .environment(\.desktopAccent, accent)
        let renderer = ImageRenderer(content: graphic)
        guard let image = renderer.cgImage, image.width <= 4096, image.height <= 4096 else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}
