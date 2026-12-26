import AppKit
import SwiftUI

struct MermaidGraphic: View {
    let layout: MermaidLayout
    var scale: CGFloat = 1
    var viewport: CGSize?
    var translation: CGSize = .zero
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var paper: Color { scheme == .dark ? Color(white: 0.12) : .white }
    private var stroke: Color { Color.primary.opacity(contrast == .increased ? 0.95 : 0.68) }

    var body: some View {
        Canvas { context, _ in
            context.translateBy(x: translation.width, y: translation.height)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: layout.origin.x, y: layout.origin.y)
            for group in layout.groups {
                let path = Path(roundedRect: group.rect, cornerRadius: 14)
                context.fill(path, with: .color(.accentColor.opacity(0.055)))
                context.stroke(path, with: .color(stroke.opacity(0.7)), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                let point = CGPoint(x: group.rect.midX, y: group.rect.minY + 10 + group.title.size.height / 2)
                title(group.title, at: point, in: &context)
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
                context.fill(path, with: .color(paper))
                context.fill(path, with: .color(.accentColor.opacity(0.1)))
                context.stroke(path, with: .color(contrast == .increased ? .primary : .accentColor), lineWidth: 1.6)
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
                title(node.title, at: point, in: &context)
            }
        }
        .frame(width: viewport?.width ?? layout.size.width * scale, height: viewport?.height ?? layout.size.height * scale)
        .background(paper)
    }

    private func title(_ label: MermaidLayout.Label, at point: CGPoint, in context: inout GraphicsContext) {
        let text = Text(verbatim: label.text).font(.system(size: label.font, weight: .medium)).foregroundColor(.primary)
        context.draw(text, at: point)
    }

    private func arrow(_ tip: CGPoint, from start: CGPoint, in context: inout GraphicsContext) {
        let angle = atan2(tip.y - start.y, tip.x - start.x)
        var path = Path()
        path.move(to: tip)
        for offset in [-0.44, 0.44] {
            path.addLine(to: CGPoint(x: tip.x - 10 * cos(angle + offset), y: tip.y - 10 * sin(angle + offset)))
        }
        path.closeSubpath()
        context.fill(path, with: .color(stroke))
    }

    /// Always export the full diagram, independent of viewport and zoom.
    static func png(_ layout: MermaidLayout, scheme: ColorScheme) -> Data? {
        let scale = min(2, 4096 / max(layout.size.width, layout.size.height))
        let graphic = MermaidGraphic(layout: layout, scale: scale).environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: graphic)
        guard let image = renderer.cgImage, image.width <= 4096, image.height <= 4096 else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}
