import AppKit
import CoreText

/// Logical points at the default reading size. The same layout is used for
/// the inline, expanded and exported drawing, with no persisted image cache.
struct MermaidLayout {
    typealias Side = MermaidDiagram.Side
    struct Label {
        let text: String
        let size: CGSize
        let font: CGFloat

        init(_ value: String, width: CGFloat = 168, font: CGFloat = 16) {
            self.font = font
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: font, weight: .medium)]
            let source = value as NSString
            let typesetter = CTTypesetterCreateWithAttributedString(NSAttributedString(string: value, attributes: attributes))
            var lines: [String] = []
            var measured: CGFloat = 0
            var offset = 0
            // Respect word boundaries and CJK line-break rules. When even
            // one cluster cannot fit, consume it intact and measure it.
            while offset < source.length {
                let suggested = CTTypesetterSuggestLineBreak(typesetter, offset, width)
                let count = max(suggested, source.rangeOfComposedCharacterSequence(at: offset).length)
                let raw = source.substring(with: NSRange(location: offset, length: count))
                let line = raw.trimmingCharacters(in: .whitespaces)
                if !line.isEmpty {
                    lines.append(line)
                    measured = max(measured, (line as NSString).size(withAttributes: attributes).width)
                }
                offset += count
            }
            text = lines.joined(separator: "\n")
            size = CGSize(width: ceil(measured) + 6, height: CGFloat(lines.count) * (font + 6))
        }
    }
    struct Box {
        var rect: CGRect
        let title: Label
    }
    struct Link {
        var points: [CGPoint]
        var label: Label?
        var center: CGPoint = .zero
        var dashed = false
        var startArrow = false
        var endArrow = true
    }
    let diagram: MermaidDiagram
    let simplePath: [Int]?
    var nodes: [Box]
    var groups: [Box] = []
    var links: [Link] = []
    var size: CGSize = .zero
    private var bounds = CGRect.null

    init(_ diagram: MermaidDiagram) {
        self.diagram = diagram
        let path = diagram.simplePath
        simplePath = path
        nodes = diagram.nodes.map { node in
            let title = Label(node.label, font: path == nil ? 16 : 14.56)
            var width = max(path == nil ? 88 : 56, title.size.width + 26)
            var height = max(42, title.size.height + (path == nil ? 24 : 21)) + (node.icon == nil ? 0 : 24)
            if node.shape == .decision { width *= 1.8; height *= 1.8 }
            if node.shape == .circle { width = max(width, height) * 1.22; height = width }
            return Box(rect: CGRect(x: 0, y: 0, width: width, height: height), title: title)
        }
        if let path {
            chain(path, direction: diagram.direction)
        } else {
            if diagram.kind == .sequence { sequence() } else { graph() }
            measure()
        }
    }

    private mutating func measure() {
        bounds = .null
        for box in nodes + groups { bounds = bounds.union(box.rect) }
        for link in links {
            for point in link.points { bounds = bounds.union(CGRect(origin: point, size: .zero)) }
            if let label = link.label { bounds = bounds.union(CGRect(center: link.center, size: label.size)) }
        }
        size = CGSize(width: ceil(bounds.width) + inset.width * 2, height: ceil(bounds.height) + inset.height * 2)
    }

    private var inset: CGSize { simplePath == nil ? CGSize(width: 26, height: 26) : CGSize(width: 16, height: 19) }
    var origin: CGPoint { CGPoint(x: inset.width - bounds.minX, y: inset.height - bounds.minY) }

    /// Reuse measured labels. The document and full-size PNG retain their
    /// original direction even when a narrow reading column stacks a chain.
    func forReading(width: CGFloat, scale: CGFloat) -> Self {
        guard let simplePath, diagram.direction.horizontal, width > 0, size.width * scale > width else { return self }
        var stacked = self
        stacked.chain(simplePath, direction: .bottom)
        return stacked
    }

    private mutating func chain(_ path: [Int], direction: Side) {
        var offset: CGFloat = 0
        for i in path {
            let length = direction.horizontal ? nodes[i].rect.width : nodes[i].rect.height
            nodes[i].rect.center = direction.advance(.zero, by: offset + length / 2)
            offset += length + (direction.horizontal ? 56 : 34)
        }
        let gap: CGFloat = direction.horizontal ? 16 : 7
        links = diagram.edges.map { edge in
            let from = direction.port(nodes[edge.from].rect)
            let to = direction.opposite.port(nodes[edge.to].rect)
            return Link(points: [direction.advance(from, by: gap), direction.advance(to, by: -gap)])
        }
        measure()
    }

    private mutating func enclose(_ indices: [Int], title: String) {
        guard !indices.isEmpty else { return }
        let label = Label(title, width: 174, font: 14)
        var frame = indices.reduce(CGRect.null) { $0.union(nodes[$1].rect) }.insetBy(dx: -14, dy: -14)
        frame.origin.y -= label.size.height + 10
        frame.size.height += label.size.height + 10
        frame.size.width = max(frame.width, label.size.width + 28)
        groups.append(Box(rect: frame, title: label))
    }

    private mutating func sequence() {
        let spacing = max(204, (nodes.map(\.rect.width).max() ?? 0) + 42)
        for i in nodes.indices {
            nodes[i].rect.center = CGPoint(x: CGFloat(i) * spacing, y: 0)
        }
        for i in diagram.groups.indices {
            enclose(nodes.indices.filter { diagram.nodes[$0].group == i }, title: diagram.groups[i])
        }
        let top = nodes.map(\.rect.maxY).max() ?? 0
        var y = top + 24
        for (i, edge) in diagram.edges.enumerated() {
            if let section = diagram.sections.first(where: { $0.first == i }) {
                let label = Label(section.title, width: 260, font: 14)
                let width = max(label.size.width + 40, CGFloat(nodes.count - 1) * spacing + 140)
                groups.append(Box(rect: CGRect(x: -48, y: y, width: width, height: 0), title: label))
                y += label.size.height + 22
            }
            let selfCall = edge.from == edge.to
            let x1 = nodes[edge.from].rect.midX, x2 = nodes[edge.to].rect.midX
            let title = Label(edge.label, width: min(320, max(168, abs(x1 - x2) - 28)), font: 14)
            y += title.size.height + 12
            let center = CGPoint(x: (x1 + x2) / 2 + (selfCall ? 46 : 0), y: y - title.size.height / 2 - 8)
            var points = [CGPoint(x: x1, y: y)]
            if selfCall {
                points.append(CGPoint(x: x1 + 60, y: y))
                y += 26
                points.append(CGPoint(x: x1 + 60, y: y))
            }
            points.append(CGPoint(x: x2, y: y))
            links.append(Link(points: points, label: title, center: center, dashed: edge.dashed, endArrow: edge.endArrow))
            y += 26
            if diagram.sections.contains(where: { $0.last == i }), let last = groups.indices.last {
                groups[last].rect.size.height = y - groups[last].rect.minY - 8
            }
        }
        for node in nodes {
            let x = node.rect.midX
            links.insert(Link(points: [CGPoint(x: x, y: node.rect.maxY), CGPoint(x: x, y: y)],
                              dashed: true, endArrow: false), at: 0)
        }
    }

    private mutating func graph() {
        let horizontal = diagram.direction.horizontal
        var batches: [[Int]] = []
        // Keep a group together even when later edges refer to its members.
        for i in nodes.indices {
            if let group = diagram.nodes[i].group {
                if !batches.contains(where: { diagram.nodes[$0[0]].group == group }) {
                    batches.append(nodes.indices.filter { diagram.nodes[$0].group == group })
                }
            } else if let last = batches.indices.last, diagram.nodes[batches[last][0]].group == nil {
                batches[last].append(i)
            } else {
                batches.append([i])
            }
        }
        if [.left, .top].contains(diagram.direction) { batches.reverse() }
        var offset: CGFloat = 0
        let labels = diagram.edges.map { Label($0.label, width: 126, font: 14) }
        let gapX = max(74, (labels.map(\.size.width).max() ?? 0) + 28)
        let gapY = max(62, (labels.map(\.size.height).max() ?? 0) + 32)
        for batch in batches {
            let grid = diagram.kind == .architecture ? architectureGrid(batch) : flowGrid(batch)
            let xs = Set(grid.values.map(\.x)).sorted(), ys = Set(grid.values.map(\.y)).sorted()
            var x: CGFloat = horizontal ? offset : 0
            for column in xs {
                let members = batch.filter { grid[$0]?.x == column }
                let width = members.map { nodes[$0].rect.width }.max() ?? 0
                for i in members { nodes[i].rect.origin.x = x + (width - nodes[i].rect.width) / 2 }
                x += width + gapX
            }
            var y: CGFloat = horizontal ? 0 : offset
            for row in ys {
                let members = batch.filter { grid[$0]?.y == row }
                let height = members.map { nodes[$0].rect.height }.max() ?? 0
                for i in members { nodes[i].rect.origin.y = y + (height - nodes[i].rect.height) / 2 }
                y += height + gapY
            }
            // Center each flow rank independently. A wide decision in one
            // rank should not open a node-sized gap in its children.
            if diagram.kind == .flow {
                let levels = horizontal ? xs : ys
                let ranks = levels.map { level in
                    batch.filter { (horizontal ? grid[$0]?.x : grid[$0]?.y) == level }
                }
                let gap = horizontal ? gapY : gapX
                let extents = ranks.map { members in
                    members.reduce(CGFloat.zero) { sum, id in
                        sum + (horizontal ? nodes[id].rect.height : nodes[id].rect.width)
                    } + CGFloat(members.count - 1) * gap
                }
                let extent = extents.max() ?? 0
                for (rank, members) in ranks.enumerated() {
                    var across = (extent - extents[rank]) / 2
                    for id in members {
                        if horizontal { nodes[id].rect.origin.y = across } else { nodes[id].rect.origin.x = across }
                        across += (horizontal ? nodes[id].rect.height : nodes[id].rect.width) + gap
                    }
                }
            }
            offset = horizontal ? x : y
            if let group = diagram.nodes[batch[0]].group {
                enclose(batch, title: diagram.groups[group])
                if let last = groups.last, horizontal { offset = max(offset, last.rect.maxX + gapX) }
            }
            if !horizontal { offset += 64 }
        }
        for (i, edge) in diagram.edges.enumerated() {
            connect(edge, title: edge.label.isEmpty ? nil : labels[i])
        }
    }

    /// A bounded topological pass. Break a cycle at the first remaining
    /// declaration and draw returning arrows in an outer lane.
    private func flowGrid(_ batch: [Int]) -> [Int: CGPoint] {
        var pending = batch
        var result: [Int: CGPoint] = [:]
        var rank: CGFloat = 0
        while !pending.isEmpty {
            let targets = Set(diagram.edges.filter { pending.contains($0.from) }.map(\.to))
            var level = pending.filter { !targets.contains($0) }
            if level.isEmpty { level = [pending[0]] }
            for (slot, id) in level.enumerated() {
                let depth = [.left, .top].contains(diagram.direction) ? -rank : rank
                let across = CGFloat(2 * slot - level.count + 1)
                result[id] = diagram.direction.horizontal ? CGPoint(x: depth, y: across) : CGPoint(x: across, y: depth)
            }
            pending.removeAll(where: level.contains)
            rank += 1
        }
        return result
    }

    private func architectureGrid(_ batch: [Int]) -> [Int: CGPoint] {
        var grid: [Int: CGPoint] = [:]
        for id in batch where grid[id] == nil {
            grid[id] = CGPoint(x: (grid.values.map(\.x).max() ?? -1) + 1, y: 0)
            var queue = [id]
            while let current = queue.popLast(), let point = grid[current] {
                for edge in diagram.edges where edge.from == current || edge.to == current {
                    let next = edge.from == current ? edge.to : edge.from
                    guard batch.contains(next), grid[next] == nil,
                          let port = edge.from == current ? edge.startSide : edge.endSide else { continue }
                    var cell = port.advance(point, by: 1)
                    while grid.values.contains(cell) {
                        if port.horizontal { cell.y += 1 } else { cell.x += 1 }
                    }
                    grid[next] = cell
                    queue.append(next)
                }
            }
        }
        return grid
    }

    private mutating func connect(_ edge: MermaidDiagram.Edge, title: Label?) {
        let a = nodes[edge.from].rect, b = nodes[edge.to].rect
        var start = edge.startSide ?? diagram.direction
        var end = edge.endSide ?? start.opposite
        let delta = start.advance(a.center, by: 1)
        let forward = (delta.x - a.midX) * (b.midX - a.midX) + (delta.y - a.midY) * (b.midY - a.midY) > 0
        if edge.startSide == nil, !forward {
            start = start.horizontal ? .bottom : (a.midX > b.midX ? .right : .left)
            end = edge.from == edge.to ? diagram.direction : start
        }
        let first = start.port(a), last = end.port(b)
        let p = start.advance(first, by: 26), q = end.advance(last, by: 26)
        var points = [first]
        var center = CGPoint(x: (first.x + last.x) / 2, y: (first.y + last.y) / 2)
        if edge.startSide != nil, start == end, first == last {
            // A self-connection through a single named port must not
            // collapse to two identical strokes.
            let perpendicular: Side = start.horizontal ? .top : .right
            let outside = start.advance(p, by: 20)
            points += [p, perpendicular.advance(p, by: 26), perpendicular.advance(outside, by: 26), outside, q]
        } else if start == end {
            if start.horizontal {
                center.x = start == .left
                    ? (nodes.map(\.rect.minX).min() ?? p.x) - 28
                    : (nodes.map(\.rect.maxX).max() ?? p.x) + 28
                points += [CGPoint(x: center.x, y: p.y), CGPoint(x: center.x, y: q.y)]
            } else {
                center.y = start == .top
                    ? (nodes.map(\.rect.minY).min() ?? p.y) - 28
                    : (nodes.map(\.rect.maxY).max() ?? p.y) + 28
                points += [CGPoint(x: p.x, y: center.y), CGPoint(x: q.x, y: center.y)]
            }
        } else if start.horizontal != end.horizontal {
            center = start.horizontal ? CGPoint(x: p.x, y: q.y) : CGPoint(x: q.x, y: p.y)
            points += [p, center, q]
        } else if edge.startSide != nil, !forward {
            // A service may already be placed by another link. Leave and
            // approach through the declared ports even if they face away.
            if start.horizontal {
                let lane = max(a.maxY, b.maxY) + 26
                points += [p, CGPoint(x: p.x, y: lane), CGPoint(x: q.x, y: lane), q]
            } else {
                let lane = max(a.maxX, b.maxX) + 26
                points += [p, CGPoint(x: lane, y: p.y), CGPoint(x: lane, y: q.y), q]
            }
        } else if edge.startSide != nil || first.x == last.x || first.y == last.y {
            if start.horizontal {
                points += [CGPoint(x: center.x, y: p.y), CGPoint(x: center.x, y: q.y)]
            } else {
                points += [CGPoint(x: p.x, y: center.y), CGPoint(x: q.x, y: center.y)]
            }
        }
        points.append(last)
        links.append(Link(points: points, label: title, center: center, dashed: edge.dashed,
                          startArrow: edge.startArrow, endArrow: edge.endArrow))
    }
}

private extension MermaidDiagram.Side {
    var horizontal: Bool { self == .left || self == .right }
    var opposite: Self {
        switch self { case .top: .bottom; case .left: .right; case .bottom: .top; case .right: .left }
    }
    func advance(_ point: CGPoint, by amount: CGFloat) -> CGPoint {
        switch self {
        case .left: CGPoint(x: point.x - amount, y: point.y)
        case .right: CGPoint(x: point.x + amount, y: point.y)
        case .top: CGPoint(x: point.x, y: point.y - amount)
        case .bottom: CGPoint(x: point.x, y: point.y + amount)
        }
    }
    func port(_ rect: CGRect) -> CGPoint { advance(rect.center, by: (horizontal ? rect.width : rect.height) / 2) }
}

private extension CGRect {
    var center: CGPoint {
        get { CGPoint(x: midX, y: midY) }
        set { origin = CGPoint(x: newValue.x - width / 2, y: newValue.y - height / 2) }
    }

    init(center: CGPoint, size: CGSize) {
        self.init(origin: .zero, size: size)
        self.center = center
    }
}
