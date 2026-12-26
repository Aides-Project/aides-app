import Foundation

extension CanvasValidators {
    public static func validateDrawing(_ value: ComponentJSON) throws {
        _ = try CanvasDrawing(value)
    }
}

/// Parsed by the host and again by the client. A drawing is data only. There
/// are no handles, canvas method names, external images or executable strings.
public struct CanvasDrawing: Sendable {
    public let width, height: Double
    public let duration: Double?
    public let background: UInt32
    public let nodes: [Node]

    public struct Node: Sendable {
        public let shape: Shape
        public let transform: Transform
        public let frames: [Frame]
        public let fill, stroke: UInt32?
        public let lineWidth: Double
        public let hit: String?

        /// Interpolate on the client. A motionless drawing needs no display timer.
        public func pose(at fraction: Double) -> Transform {
            guard let first = frames.first, let last = frames.last else { return transform }
            guard fraction.isFinite, fraction > 0 else { return first.pose }
            guard fraction < 1, let end = frames.firstIndex(where: { $0.t >= fraction }) else { return last.pose }
            let a = frames[end - 1], b = frames[end]
            let progress = (fraction - a.t) / (b.t - a.t)
            func mix(_ x: Double, _ y: Double) -> Double { x + (y - x) * progress }
            return Transform(x: mix(a.pose.x, b.pose.x), y: mix(a.pose.y, b.pose.y),
                             rotation: mix(a.pose.rotation, b.pose.rotation), scale: mix(a.pose.scale, b.pose.scale))
        }
    }

    public enum Shape: Sendable {
        case group([Node])
        case path([Point], closed: Bool)
        case rect(width: Double, height: Double)
        case circle(radius: Double)
        case text(String, size: Double)
    }

    public struct Transform: Sendable {
        public let x, y, rotation, scale: Double
    }

    public struct Frame: Sendable {
        public let t: Double
        public let pose: Transform
    }

    public struct Point: Sendable {
        public let x, y: Double
    }

    public init(_ input: ComponentJSON) throws {
        try input.only(["width", "height", "duration", "background", "nodes"])
        width = try input.scalar("width", 64...2_048)
        height = try input.scalar("height", 64...2_048)
        guard (0.125...8).contains(width / height) else { throw Invalid.bounds }
        background = try input.rgb("background") ?? 0xffffff
        let seconds = try input["duration"].map { _ in try input.scalar("duration", 0.1...600) }
        var parser = Parser()
        nodes = try parser.nodes(input["nodes"], depth: 0, smallest: 1, largest: 1)
        guard parser.frames == 1_024 || seconds != nil else { throw Invalid.timeline }
        duration = parser.frames == 1_024 ? nil : seconds
    }

    fileprivate enum Invalid: Error { case fields, bounds, budget, timeline }
    private struct Parser {
        var remaining = 256, points = 8_192, bytes = 4_096, frames = 1_024
        // Limit pathological full-screen zigzags, even when point count is small.
        var length = 250_000.0

        mutating func nodes(_ value: ComponentJSON?, depth: Int, smallest: Double, largest: Double) throws -> [Node] {
            guard let array = value?.arrayValue, !array.isEmpty,
                  depth <= 5, array.count <= remaining else { throw Invalid.budget }
            remaining -= array.count
            return try array.map { try node($0, depth: depth, smallest: smallest, largest: largest) }
        }

        mutating func node(_ item: ComponentJSON, depth: Int, smallest: Double, largest: Double) throws -> Node {
            var fields: Set<String> = ["shape", "x", "y", "scale", "rotation", "frames"]
            let base = try item.pose()
            var motion: [Frame] = []
            if let timeline = item["frames"] {
                guard let array = timeline.arrayValue, (2...120).contains(array.count), array.count <= frames,
                      array.first?["t"] == .number(0), array.last?["t"] == .number(1) else { throw Invalid.timeline }
                frames -= array.count
                for frame in array {
                    try frame.only(["t", "x", "y", "scale", "rotation"])
                    let t = try frame.scalar("t", 0...1)
                    guard t > (motion.last?.t ?? -1) else { throw Invalid.timeline }
                    motion.append(Frame(t: t, pose: try frame.pose(defaults: base)))
                }
            }
            let scales = motion.map(\.pose.scale) + [base.scale]
            let low = smallest * (scales.min() ?? 1), high = largest * (scales.max() ?? 1)
            guard low >= 0.02, high <= 8 else { throw Invalid.bounds }

            let shape: Shape
            var stroke = try item.rgb("stroke"), fill = try item.rgb("fill")
            let line = try item.scalar("lineWidth", 0.1...24, fallback: 1)
            switch item["shape"]?.stringValue {
            case "group":
                fields.insert("children")
                shape = .group(try nodes(item["children"], depth: depth + 1, smallest: low, largest: high))
            case "text":
                fields.formUnion(["text", "size", "fill"])
                guard let text = item["text"]?.stringValue, !text.isEmpty, text.utf8.count <= min(512, bytes),
                      !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
                else { throw Invalid.bounds }
                bytes -= text.utf8.count
                let size = try item.scalar("size", 6...96, fallback: 16)
                guard size * high <= 160 else { throw Invalid.bounds }
                shape = .text(text, size: size)
                fill = fill ?? 0x202020
            case "rect", "circle", "path":
                fields.formUnion(["stroke", "fill", "lineWidth", "hit"])
                if stroke == nil, fill == nil { stroke = 0x202020 }
                guard stroke != nil || item["lineWidth"] == nil else { throw Invalid.fields }
                if item["shape"] == .string("circle") {
                    fields.insert("r")
                    shape = .circle(radius: try item.scalar("r", 0.01...4_096))
                } else if item["shape"] == .string("rect") {
                    fields.formUnion(["width", "height"])
                    shape = .rect(width: try item.scalar("width", 0.01...4_096),
                                  height: try item.scalar("height", 0.01...4_096))
                } else {
                    fields.formUnion(["points", "closed"])
                    guard let array = item["points"]?.arrayValue, array.count >= 2, array.count <= points,
                          item["closed"] == nil || item["closed"]?.boolValue != nil else { throw Invalid.budget }
                    points -= array.count
                    var path: [Point] = []
                    for pair in array {
                        guard let p = pair.arrayValue, p.count == 2,
                              case .number(let x) = p[0], case .number(let y) = p[1],
                              abs(x) <= 8_192, abs(y) <= 8_192 else { throw Invalid.bounds }
                        if let previous = path.last {
                            length -= hypot(x - previous.x, y - previous.y) * high
                            guard length >= 0 else { throw Invalid.budget }
                        }
                        path.append(Point(x: x, y: y))
                    }
                    let closed = item["closed"]?.boolValue ?? (fill != nil)
                    guard fill == nil || (closed && path.count >= 3) else { throw Invalid.fields }
                    shape = .path(path, closed: closed)
                }
            default: throw Invalid.fields
            }
            try item.only(fields)
            if let hit = item["hit"] {
                guard let id = hit.stringValue, id.utf8.count <= 64,
                      id != "constructor", id != "prototype",
                      id.wholeMatch(of: /[A-Za-z][A-Za-z0-9_]*/) != nil else { throw Invalid.fields }
            }
            return Node(shape: shape, transform: base, frames: motion, fill: fill, stroke: stroke,
                        lineWidth: line, hit: item["hit"]?.stringValue)
        }
    }
}

private extension ComponentJSON {
    func only(_ keys: Set<String>) throws {
        guard let dict = objectValue, dict.count <= keys.count, dict.keys.allSatisfy(keys.contains)
        else { throw CanvasDrawing.Invalid.fields }
    }

    func scalar(_ key: String, _ range: ClosedRange<Double>, fallback: Double? = nil) throws -> Double {
        if self[key] == nil, let fallback { return fallback }
        guard case .number(let value) = self[key], range.contains(value) else { throw CanvasDrawing.Invalid.bounds }
        return value
    }

    func pose(defaults: CanvasDrawing.Transform? = nil) throws -> CanvasDrawing.Transform {
        try .init(x: scalar("x", -8_192...8_192, fallback: defaults?.x ?? 0),
                  y: scalar("y", -8_192...8_192, fallback: defaults?.y ?? 0),
                  rotation: scalar("rotation", -1_000...1_000, fallback: defaults?.rotation ?? 0),
                  scale: scalar("scale", 0.02...8, fallback: defaults?.scale ?? 1))
    }

    func rgb(_ key: String) throws -> UInt32? {
        guard let item = self[key] else { return nil }
        guard let value = item.stringValue, value.utf8.count == 7, value.first == "#",
              value.dropFirst().allSatisfy(\.isHexDigit), let color = UInt32(value.dropFirst(), radix: 16)
        else { throw CanvasDrawing.Invalid.bounds }
        return color
    }
}
