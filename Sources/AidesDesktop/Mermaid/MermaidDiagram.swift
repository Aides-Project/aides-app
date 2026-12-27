import Foundation

/// A deliberately small, pinned grammar. Only value types cross into the
/// drawing layer. There is no HTML, plugin, URL, CSS or executable output.
struct MermaidDiagram: Equatable, Sendable {
    enum Kind: Sendable { case flow, sequence, architecture }
    enum Side: String, Sendable { case left = "L", right = "R", top = "T", bottom = "B" }
    enum Shape: Sendable { case rectangle, rounded, decision, circle }
    struct Node: Equatable, Sendable {
        let name: String
        var label: String
        var shape: Shape = .rectangle
        var group: Int?
        var icon: String?
    }
    struct Edge: Equatable, Sendable {
        let from, to: Int
        var label: String = ""
        var dashed = false
        var startArrow = false
        var endArrow = true
        var startSide, endSide: Side?
    }
    struct Section: Equatable, Sendable {
        var title: String
        var first, last: Int
    }
    let kind: Kind
    var direction: Side = .bottom
    var nodes: [Node] = []
    var edges: [Edge] = []
    var groups: [String] = []
    var sections: [Section] = []

    /// Only an unambiguous path may reflow. Declarations can come before
    /// the edges, so neither array order nor an edge count proves a chain.
    var simplePath: [Int]? {
        guard kind == .flow, groups.isEmpty, (2...5).contains(nodes.count),
              edges.count == nodes.count - 1,
              nodes.allSatisfy({ $0.shape == .rectangle || $0.shape == .rounded }) else { return nil }
        var next: [Int: Int] = [:]
        var starts = Set(nodes.indices)
        for edge in edges {
            guard edge.label.isEmpty, edge.endArrow, !edge.startArrow, !edge.dashed,
                  next[edge.from] == nil, starts.remove(edge.to) != nil else { return nil }
            next[edge.from] = edge.to
        }
        guard let start = starts.first else { return nil }
        var path = [start]
        while let last = path.last, let target = next.removeValue(forKey: last) { path.append(target) }
        return next.isEmpty ? path : nil
    }

    struct Failure: Error, Equatable {
        enum Reason { case header, syntax, limit, unsafe, unclosed, missing }
        let line: Int
        let reason: Reason
    }

    static func parse(_ source: String) throws(Failure) -> Self {
        guard source.utf8.count <= 16_384 else { throw Failure(line: 1, reason: .limit) }
        var parser = Parser()
        for (index, raw) in source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            parser.line = index + 1
            guard index < 256, raw.utf8.count <= 1_024 else { throw parser.error(.limit) }
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.contains("%%{") else { throw parser.error(.unsafe) }
            if trimmed.isEmpty || trimmed.hasPrefix("%%") { continue }
            let lower = trimmed.lowercased()
            guard !["://", "javascript:", "data:", "file:", "mailto:", "click ", "href=", "@{", "]]>",
                    "</", "<!", ":::"].contains(where: lower.contains),
                  trimmed.unicodeScalars.allSatisfy({ $0 == "\t" || (!$0.properties.isBidiControl && $0.properties.generalCategory != .control) })
            else { throw parser.error(.unsafe) }
            for statement in trimmed.split(separator: ";") {
                parser.rest = statement[...]
                parser.skip()
                if !parser.rest.isEmpty { try parser.read() }
            }
        }
        guard parser.started else { throw parser.error(.header) }
        guard parser.group == nil, parser.section == nil else { throw parser.error(.unclosed) }
        guard !parser.diagram.nodes.isEmpty else { throw parser.error(.missing) }
        return parser.diagram
    }

    private struct Parser {
        var line = 1
        var started = false
        var rest: Substring = ""
        var diagram = MermaidDiagram(kind: .flow)
        var group: Int?
        var groupNames: [String: Int] = [:]
        var section: Int?

        func error(_ reason: Failure.Reason = .syntax) -> Failure { Failure(line: line, reason: reason) }
        mutating func skip() { rest = rest.drop(while: \.isWhitespace) }

        mutating func take(_ token: String) -> Bool {
            guard rest.hasPrefix(token) else { return false }
            rest = rest.dropFirst(token.count)
            skip()
            return true
        }

        mutating func keyword(_ word: String) -> Bool {
            guard rest.hasPrefix(word), rest.dropFirst(word.count).first?.isWhitespace == true else { return false }
            return take(word)
        }

        mutating func name() throws(Failure) -> String {
            let start = rest.startIndex
            while let c = rest.first {
                if c.isLetter || c.isNumber || c == "_" || (c == "-" && rest.dropFirst().first?.isLetter == true) {
                    rest.removeFirst()
                } else { break }
            }
            let result = String(rest.base[start..<rest.startIndex])
            guard !result.isEmpty, result.utf8.count <= 96 else { throw error() }
            skip()
            return result
        }

        mutating func label(until delimiter: String? = nil) throws(Failure) -> String {
            let value: Substring
            if let delimiter {
                guard let range = rest.range(of: delimiter) else { throw error(.unclosed) }
                value = rest[..<range.lowerBound]
                rest = rest[range.upperBound...]
                skip()
            } else {
                value = rest
                rest = ""
            }
            var result = value.trimmingCharacters(in: .whitespaces)
            if result.count >= 2, result.first == "\"", result.last == "\"" {
                result = String(result.dropFirst().dropLast())
            }
            guard !result.isEmpty, !result.contains("<"), !result.contains(">"), !result.contains("\"")
            else { throw error(.unsafe) }
            guard result.count <= 128, result.utf8.count <= 512 else { throw error(.limit) }
            return result
        }

        mutating func node(_ id: String, label: String? = nil, shape: Shape = .rectangle,
                           icon: String? = nil) throws(Failure) -> Int {
            if let index = diagram.nodes.firstIndex(where: { $0.name == id }) {
                if let label {
                    diagram.nodes[index].label = label
                    diagram.nodes[index].shape = shape
                }
                if let group, diagram.nodes[index].group == nil { diagram.nodes[index].group = group }
                return index
            }
            guard diagram.nodes.count < 36 else { throw error(.limit) }
            diagram.nodes.append(Node(name: id, label: label ?? id, shape: shape, group: group, icon: icon))
            return diagram.nodes.count - 1
        }

        mutating func addGroup(_ title: String) throws(Failure) -> Int {
            guard diagram.groups.count < 12 else { throw error(.limit) }
            diagram.groups.append(title)
            return diagram.groups.count - 1
        }

        mutating func append(_ edge: Edge) throws(Failure) {
            guard diagram.edges.count < 64 else { throw error(.limit) }
            diagram.edges.append(edge)
        }

        mutating func read() throws(Failure) {
            if !started {
                if keyword("graph") || keyword("flowchart") {
                    switch rest {
                    case "LR": diagram.direction = .right
                    case "RL": diagram.direction = .left
                    case "TD", "TB": diagram.direction = .bottom
                    case "BT": diagram.direction = .top
                    default: throw error(.header)
                    }
                } else if rest == "sequenceDiagram" {
                    diagram = MermaidDiagram(kind: .sequence)
                } else if rest == "architecture-beta" || rest == "architecture" {
                    diagram = MermaidDiagram(kind: .architecture, direction: .right)
                } else { throw error(.header) }
                started = true
                return
            }
            if rest == "end" {
                if section != nil {
                    try finishSection()
                } else if let group, diagram.nodes.contains(where: { $0.group == group }) {
                    self.group = nil
                } else { throw error() }
                return
            }
            switch diagram.kind {
            case .flow: try flow()
            case .architecture: try architecture()
            case .sequence: try sequence()
            }
            guard rest.isEmpty else { throw error() }
        }

        mutating func flowNode() throws(Failure) -> Int {
            let id = try name()
            for (open, close, shape) in [("((", "))", Shape.circle), ("[", "]", .rectangle),
                                         ("(", ")", .rounded), ("{", "}", .decision)] where take(open) {
                let title = try label(until: close)
                return try node(id, label: title, shape: shape)
            }
            return try node(id)
        }

        mutating func flow() throws(Failure) {
            if keyword("subgraph") {
                guard group == nil else { throw error() }
                if rest.contains("[") {
                    _ = try name()
                    guard take("[") else { throw error() }
                    let title = try label(until: "]")
                    group = try addGroup(title)
                } else {
                    let title = try label()
                    group = try addGroup(title)
                }
                return
            }
            var from = try flowNode()
            while !rest.isEmpty {
                let dashed = take("-.->")
                let plain = !dashed && take("---")
                let both = !dashed && !plain && take("<-->")
                var text = ""
                if !dashed && !plain && !both && !take("-->") {
                    guard take("--") else { throw error() }
                    text = try label(until: "-->")
                }
                if text.isEmpty && take("|") { text = try label(until: "|") }
                let to = try flowNode()
                try append(Edge(from: from, to: to, label: text, dashed: dashed, startArrow: both, endArrow: !plain))
                from = to
            }
        }

        mutating func finishSection() throws(Failure) {
            guard let section, diagram.sections[section].first < diagram.edges.count else { throw error() }
            diagram.sections[section].last = diagram.edges.count - 1
            self.section = nil
        }

        mutating func sequence() throws(Failure) {
            if keyword("box") {
                guard group == nil else { throw error() }
                let title = try label()
                group = try addGroup(title)
            } else if keyword("participant") || keyword("actor") {
                let id = try name()
                let title = keyword("as") ? try label() : id
                _ = try node(id, label: title, shape: .rounded)
            } else if ["loop ", "alt ", "opt ", "else "].contains(where: rest.hasPrefix) {
                if rest.hasPrefix("else ") { try finishSection() }
                guard section == nil else { throw error() }
                let title = try label()
                section = diagram.sections.count
                diagram.sections.append(Section(title: title, first: diagram.edges.count, last: diagram.edges.count))
            } else {
                let first = try name()
                let dashed = rest.hasPrefix("--")
                let arrow = take(dashed ? "-->>" : "->>")
                guard arrow || take(dashed ? "-->" : "->") else { throw error() }
                let last = try name()
                guard take(":") else { throw error() }
                let message = try label()
                let from = try node(first), to = try node(last)
                try append(Edge(from: from, to: to, label: message, dashed: dashed, endArrow: arrow))
            }
        }

        mutating func architecture() throws(Failure) {
            let isGroup = keyword("group")
            if isGroup || keyword("service") {
                let id = try name()
                guard groupNames[id] == nil, !diagram.nodes.contains(where: { $0.name == id }) else { throw error() }
                var icon: String?
                if take("(") {
                    icon = try name()
                    guard take(")"), ["cloud", "database", "disk", "internet", "server"].contains(icon) else {
                        throw error()
                    }
                }
                let title = take("[") ? try label(until: "]") : id
                if isGroup {
                    groupNames[id] = try addGroup(title)
                } else {
                    if keyword("in") {
                        let key = try name()
                        guard let parent = groupNames[key] else { throw error(.missing) }
                        group = parent
                    }
                    _ = try node(id, label: title, icon: icon)
                    group = nil
                }
                return
            }
            let first = try name()
            guard take(":"), let start = Side(rawValue: try name()) else { throw error() }
            let back = take("<")
            guard take("--") else { throw error() }
            let forward = take(">")
            guard let end = Side(rawValue: try name()), take(":") else { throw error() }
            let last = try name()
            guard let from = diagram.nodes.firstIndex(where: { $0.name == first }),
                  let to = diagram.nodes.firstIndex(where: { $0.name == last }) else { throw error(.missing) }
            try append(Edge(from: from, to: to, startArrow: back, endArrow: forward, startSide: start, endSide: end))
        }
    }
}
