import CoreGraphics
import Foundation

extension CanvasValidators {
    public static func validateLayout(_ work: CanvasWork) throws {
        _ = try CanvasLayout(work)
    }
}

/// Typed display data only. There are no links, generic attributes, document
/// handles or callbacks. Only identifiers from the work can produce controls.
public struct CanvasLayout: Sendable {
    public struct Node: Sendable {
        public enum Content: Sendable {
            case group([Node])
            case text(String, heading: Int)
            case output(String)
            case control(CanvasControl)
        }

        public let content: Content
        public let style: Style
        fileprivate let condition: (key: String, value: ComponentJSON)?

        public func visible(in state: ComponentJSON) -> Bool {
            guard let condition else { return true }
            return state[condition.key] == condition.value
        }
    }

    public let nodes: [Node]
    public let vector: Vector?
    public let plain: Bool

    public init(_ work: CanvasWork) throws {
        guard work.controls.count <= CanvasLimits.controlCount, work.css == nil || work.html != nil
        else { throw LayoutError.budget }
        var compiler = Compiler(work: work, styles: try Style.parse(work.css))
        var roots = [Node]()
        if let html = work.html {
            var parser = try CanvasMarkup(html)
            roots = try parser.parse().map { try compiler.node($0) }
        }
        for control in work.controls where !compiler.used.contains(control.id) {
            roots.append(Node(content: .control(control), style: .init(), condition: nil))
        }
        nodes = roots
        plain = work.html == nil
        if let svg = work.svg {
            var parser = try CanvasMarkup(svg)
            let roots = try parser.parse()
            guard roots.count == 1, let root = roots.first else { throw LayoutError.shape }
            vector = try Vector(root)
        } else {
            vector = nil
        }
    }

    private struct Compiler {
        let work: CanvasWork
        let styles: [String: Style]
        var used = Set<String>()

        mutating func node(_ source: CanvasElement) throws -> Node {
            let style: Style
            if let name = source.attributes["class"] {
                guard let value = styles[name] else { throw LayoutError.style }
                style = value
            } else { style = .init() }
            let condition = try source.attributes["data-when"].map { expression -> (String, ComponentJSON) in
                let parts = expression.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { throw LayoutError.binding }
                let key = String(parts[0]), value = String(parts[1])
                switch work.initialState[key] {
                case .bool:
                    guard let boolean = Bool(value) else { throw LayoutError.binding }
                    return (key, .bool(boolean))
                case .string: return (key, .string(value))
                default: throw LayoutError.binding
                }
            }
            let base: Set<String> = ["class", "data-when"]
            let content: Node.Content
            switch source.name {
            case "div", "main", "section":
                try source.allows(base)
                guard source.text.isEmpty, !source.children.isEmpty else { throw LayoutError.grammar }
                content = .group(try source.children.map { try node($0) })
            case "p", "span", "h1", "h2":
                try source.allows(base)
                guard source.children.isEmpty, !source.text.isEmpty else { throw LayoutError.grammar }
                content = .text(source.text, heading: source.name == "h1" ? 1 : source.name == "h2" ? 2 : 0)
            case "output":
                try source.allows(base.union(["data-key"]))
                let key = try source.require("data-key")
                guard source.text.isEmpty, source.children.isEmpty else { throw LayoutError.grammar }
                switch work.initialState[key] {
                case .bool, .number, .string, .null: content = .output(key)
                default: throw LayoutError.binding
                }
            case "input", "button", "select":
                try source.allows(base.union(["data-control"]))
                let id = try source.require("data-control")
                guard source.text.isEmpty, source.children.isEmpty, used.insert(id).inserted,
                      let control = work.controls.first(where: { $0.id == id }),
                      source.name == "input" || source.name == control.kind.rawValue
                else { throw LayoutError.binding }
                content = .control(control)
            default: throw LayoutError.grammar
            }
            return Node(content: content, style: style, condition: condition)
        }
    }
}

extension CanvasLayout {
    public struct Vector: Sendable {
        public enum Paint: Sendable { case foreground, none, rgb(UInt32) }
        public struct Mark: Sendable {
            public enum Shape: Sendable {
                case rect(CGRect), circle(CGRect)
                case polyline([CGPoint], closed: Bool)
                case text(String, at: CGPoint, size: Double)
            }
            public let shape: Shape
            public let fill, stroke: Paint
            public let lineWidth: Double
        }

        public let size: CGSize
        public let marks: [Mark]

        fileprivate init(_ root: CanvasElement) throws {
            try root.allows(["viewBox"])
            guard root.name == "svg", root.text.isEmpty, !root.children.isEmpty else { throw LayoutError.shape }
            let view = try Self.numbers(root.require("viewBox"))
            guard view.count == 4, view[0] == 0, view[1] == 0,
                  (16...4096).contains(view[2]), (16...4096).contains(view[3]),
                  (0.25...8).contains(view[2] / view[3]) else { throw LayoutError.shape }
            size = CGSize(width: view[2], height: view[3])
            var remaining = 2048
            marks = try root.children.map { try Self.mark($0, remaining: &remaining) }
        }

        private static func mark(_ source: CanvasElement, remaining: inout Int) throws -> Mark {
            guard source.children.isEmpty, source.name == "text" || source.text.isEmpty else { throw LayoutError.shape }
            func n(_ key: String, _ range: ClosedRange<Double> = -8192...8192, fallback: Double? = nil) throws -> Double {
                if source.attributes[key] == nil, let fallback { return fallback }
                let value = try number(source.require(key))
                guard range.contains(value) else { throw LayoutError.shape }
                return value
            }
            func paint(_ key: String, fallback: Paint) throws -> Paint {
                guard let value = source.attributes[key] else { return fallback }
                return value == "none" ? .none : .rgb(try Style.rgb(value))
            }
            let common: Set<String> = ["fill", "stroke", "stroke-width"]
            let shape: Mark.Shape
            switch source.name {
            case "rect":
                try source.allows(common.union(["x", "y", "width", "height"]))
                shape = try .rect(CGRect(x: n("x", fallback: 0), y: n("y", fallback: 0),
                                         width: n("width", 0.01...8192), height: n("height", 0.01...8192)))
            case "circle":
                try source.allows(common.union(["cx", "cy", "r"]))
                let radius = try n("r", 0.01...4096)
                shape = try .circle(CGRect(x: n("cx") - radius, y: n("cy") - radius,
                                           width: radius * 2, height: radius * 2))
            case "line":
                try source.allows(common.union(["x1", "y1", "x2", "y2"]))
                shape = try .polyline([CGPoint(x: n("x1"), y: n("y1")), CGPoint(x: n("x2"), y: n("y2"))], closed: false)
            case "polyline", "polygon":
                try source.allows(common.union(["points"]))
                let values = try numbers(source.require("points"))
                let closed = source.name == "polygon"
                remaining -= values.count / 2
                guard remaining >= 0, values.count.isMultiple(of: 2), values.count >= (closed ? 6 : 4)
                else { throw LayoutError.budget }
                shape = .polyline(stride(from: 0, to: values.count, by: 2).map {
                    CGPoint(x: values[$0], y: values[$0 + 1])
                }, closed: closed)
            case "text":
                try source.allows(["x", "y", "fill", "font-size"])
                guard (1...256).contains(source.text.utf8.count) else { throw LayoutError.shape }
                shape = try .text(source.text, at: CGPoint(x: n("x"), y: n("y")),
                                  size: n("font-size", 6...96, fallback: 14))
            default: throw LayoutError.shape
            }
            let open = source.name == "line" || source.name == "polyline"
            return try Mark(shape: shape, fill: paint("fill", fallback: open ? .none : .foreground),
                            stroke: paint("stroke", fallback: open ? .foreground : .none),
                            lineWidth: n("stroke-width", 0.1...32, fallback: 1))
        }

        private static func number(_ string: String) throws -> Double {
            guard string.utf8.count <= 32,
                  string.utf8.allSatisfy({ (48...57).contains($0) || [43, 45, 46, 69, 101].contains($0) }),
                  let number = Double(string), (-8192...8192).contains(number) else { throw LayoutError.shape }
            return number
        }

        private static func numbers(_ string: String) throws -> [Double] {
            try string.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map { try number(String($0)) }
        }
    }
}
