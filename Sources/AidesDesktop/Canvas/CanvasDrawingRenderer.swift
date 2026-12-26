import AidesCore
import AppKit
import CoreText

/// The same immutable display list drives native drawing, hit testing and PNG.
/// Transforms are resolved locally. Even when paired, an animation doesn't
/// generate events, ask the model for frames or enter the script runtime.
struct CanvasDrawingRenderer {
    private struct Layer {
        let chain: [CanvasDrawing.Node]
        let node: CanvasDrawing.Node
        let path: CGPath?
        let text: CTLine?

        func transform(_ fraction: Double) -> CGAffineTransform {
            chain.reduce(.identity) { transform, item in
                let pose = item.pose(at: fraction)
                return transform.translatedBy(x: pose.x, y: pose.y)
                    .rotated(by: pose.rotation).scaledBy(x: pose.scale, y: pose.scale)
            }
        }
    }

    let size: CGSize
    let duration: Double?
    let labels: [String]
    private let background: CGColor
    private let layers: [Layer]

    init(_ value: ComponentJSON) throws {
        let drawing = try CanvasDrawing(value)
        size = CGSize(width: drawing.width, height: drawing.height)
        duration = drawing.duration
        background = Self.color(drawing.background)
        var items: [Layer] = [], texts: [String] = []
        func append(_ nodes: [CanvasDrawing.Node], parents: [CanvasDrawing.Node]) {
            for node in nodes {
                let chain = parents + [node]
                let path: CGPath
                switch node.shape {
                case .group(let children):
                    append(children, parents: chain)
                    continue
                case .circle(let radius):
                    path = CGPath(ellipseIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2),
                                  transform: nil)
                case .rect(let width, let height):
                    path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: height), transform: nil)
                case .path(let points, let closed):
                    let line = CGMutablePath()
                    line.addLines(between: points.map { CGPoint(x: $0.x, y: $0.y) })
                    if closed { line.closeSubpath() }
                    path = line
                case .text(let label, let size):
                    texts.append(label)
                    let attributes: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: size),
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): Self.color(node.fill ?? 0)
                    ]
                    let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attributes))
                    items.append(Layer(chain: chain, node: node, path: nil, text: line))
                    continue
                }
                items.append(Layer(chain: chain, node: node, path: path, text: nil))
            }
        }
        append(drawing.nodes, parents: [])
        layers = items
        labels = texts
    }

    private static func color(_ rgb: UInt32) -> CGColor {
        CGColor(srgbRed: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                blue: Double(rgb & 255) / 255, alpha: 1)
    }

    struct Viewport: Equatable {
        var zoom: CGFloat = 1
        var pan: CGSize = .zero // Fraction of the unzoomed image, survives host resize.
        var fraction = 0.0

        func moved(zoom newZoom: CGFloat, translation: CGSize = .zero) -> Self {
            let level = min(6, max(1, newZoom))
            let edge = (level - 1) / 2
            func bounded(_ position: CGFloat, _ delta: CGFloat) -> CGFloat {
                min(edge, max(-edge, position * level / zoom + delta))
            }
            return Self(zoom: level, pan: CGSize(width: bounded(pan.width, translation.width),
                                                 height: bounded(pan.height, translation.height)), fraction: fraction)
        }

        func transform(_ size: CGSize) -> CGAffineTransform {
            CGAffineTransform(translationX: size.width * (0.5 + pan.width), y: size.height * (0.5 + pan.height))
                .scaledBy(x: zoom, y: zoom).translatedBy(x: -size.width * 0.5, y: -size.height * 0.5)
        }
    }

    func hit(at point: CGPoint, bounds: CGSize, viewport: Viewport) -> String? {
        guard bounds.width > 0, bounds.height > 0, CGRect(origin: .zero, size: bounds).contains(point) else { return nil }
        let ratio = size.width / bounds.width
        let logical = CGPoint(x: point.x * ratio, y: point.y * size.height / bounds.height)
            .applying(viewport.transform(size).inverted())
        for layer in layers.reversed() {
            guard let path = layer.path else { continue }
            let transform = layer.transform(viewport.fraction)
            let p = logical.applying(transform.inverted())
            // A foreground object without a hit blocks a target underneath.
            if layer.node.fill != nil, path.contains(p) { return layer.node.hit }
            if layer.node.stroke != nil {
                let width = max(layer.node.lineWidth, 6 * ratio / (viewport.zoom * hypot(transform.a, transform.b)))
                guard path.boundingBoxOfPath.insetBy(dx: -width, dy: -width).contains(p) else { continue }
                let outline = path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 1)
                if outline.contains(p) { return layer.node.hit }
            }
        }
        return nil
    }

    func draw(in context: CGContext, bounds: CGSize, viewport: Viewport) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.scaleBy(x: bounds.width / size.width, y: bounds.height / size.height)
        let canvas = CGRect(origin: .zero, size: size)
        context.clip(to: canvas)
        context.setFillColor(background)
        context.fill(canvas)
        context.concatenate(viewport.transform(size))
        context.setLineJoin(.round)
        context.setLineCap(.round)
        for layer in layers {
            context.saveGState()
            defer { context.restoreGState() }
            context.concatenate(layer.transform(viewport.fraction))
            if let text = layer.text {
                context.textMatrix = .identity
                context.textPosition = .zero
                context.scaleBy(x: 1, y: -1)
                CTLineDraw(text, context)
            } else if let path = layer.path {
                let node = layer.node
                let box = path.boundingBoxOfPath.insetBy(dx: -node.lineWidth, dy: -node.lineWidth)
                guard box.intersects(context.boundingBoxOfClipPath) else { continue }
                if let fill = node.fill { context.setFillColor(Self.color(fill)) }
                if let stroke = node.stroke {
                    context.setStrokeColor(Self.color(stroke))
                    context.setLineWidth(node.lineWidth)
                }
                context.addPath(path)
                context.drawPath(using: node.fill == nil ? .stroke : node.stroke == nil ? .fill : .fillStroke)
            }
        }
    }

    func png(_ viewport: Viewport) throws -> Data {
        let width = Int(size.width.rounded()), height = Int(size.height.rounded())
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw CocoaError(.fileWriteUnknown)
        }
        bitmap.translateBy(x: 0, y: CGFloat(height))
        bitmap.scaleBy(x: 1, y: -1)
        draw(in: bitmap, bounds: CGSize(width: width, height: height), viewport: viewport)
        guard let image = bitmap.makeImage(),
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return data
    }
}
