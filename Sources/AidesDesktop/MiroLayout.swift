import AidesCore
import Foundation

/// Geometry stays in board coordinates. Only the host translates targets back
/// into the parent's coordinate space, after verifying the frame revision.
struct MiroLayout {
    struct Item: Identifiable {
        let row: ComponentJSON
        let center: CGPoint
        let size: CGSize
        let rotation: Double
        var id: String { row.fieldID }
        var frame: String { row.text("frame") }
        var title: String { row.text("title") }
        var isFrame: Bool { row.text("kind") == "frame" }
        var writable: Bool { !isFrame && rotation == 0 && !row.flag("locked") && row.flag("editable") }
        var rect: CGRect { bounds(at: center) }
        func bounds(at point: CGPoint) -> CGRect {
            let angle = rotation * .pi / 180
            let c = abs(cos(angle)), s = abs(sin(angle))
            let w = size.width * c + size.height * s, h = size.height * c + size.width * s
            return CGRect(x: point.x - w/2, y: point.y - h/2, width: w, height: h)
        }

        init?(_ row: ComponentJSON) {
            guard ["frame","shape","sticky_note"].contains(row.text("kind")),
                  row.text("version").wholeMatch(of: /[a-f0-9]{64}/) != nil,
                  case .number(let x) = row["x"], case .number(let y) = row["y"],
                  abs(x) <= 1e6, abs(y) <= 1e6,
                  case .number(let w) = row["width"], case .number(let h) = row["height"],
                  w > 0, h > 0, w <= 1e6, h <= 1e6,
                  case .number(let angle) = row["rotation"], abs(angle) <= 360,
                  row.text("origin") == "center",
                  row.text("relativeTo") == (row.text("frame") == "canvas" ? "canvas_center" : "parent_top_left")
            else { return nil }
            self.row = row
            center = CGPoint(x:x,y:y)
            size = CGSize(width:w,height:h)
            rotation = angle
        }
    }

    struct Preview: Equatable {
        let operation: String
        let input: ComponentJSON
        let overlaps: [String]
        var moves: [ComponentJSON] { input.items("moves") }
    }

    let resource, name, version, asOf: String
    let items: [Item]
    let byID: [String:Item]
    let connectors: [ComponentJSON]
    var partial: Bool { version.isEmpty }

    init?(_ data: ComponentJSON, resource: String) {
        let rows = data.items("items")
        guard data.text("resource") == resource, resource == "miro." + data.text("team") + "." + data.text("board"),
              ["ok","empty","partial"].contains(data.text("status")), data["items"]?.arrayValue != nil,
              rows.count <= 1000, Set(rows.map(\.fieldID)).count == rows.count,
              rows.allSatisfy({ $0.fieldID.wholeMatch(of: /[1-9][0-9]{0,23}/) != nil }) else { return nil }
        let links = rows.filter { $0.text("kind") == "connector" }
        let elements = rows.compactMap(Item.init)
        guard links.count + elements.count == rows.count else { return nil }
        let index = Dictionary(uniqueKeysWithValues: elements.map { ($0.id, $0) })
        let complete = data.text("status") != "partial" &&
            data.text("boardVersion").wholeMatch(of: /[a-f0-9]{64}/) != nil &&
            elements.allSatisfy { $0.frame == "canvas" || (!$0.isFrame && index[$0.frame]?.isFrame == true) }
        self.resource = resource
        name = data.text("name")
        asOf = data.text("asOf")
        version = complete ? data.text("boardVersion") : ""
        byID = index
        items = elements
        connectors = links
    }

    func visible(in frame: String) -> [Item] {
        items.filter { frame.isEmpty || $0.id == frame || $0.frame == frame }
    }

    func selection(in rect: CGRect, frame: String, tap: Bool, preview: Preview? = nil) -> Set<String> {
        var positions = [String:CGPoint]()
        for row in preview?.moves ?? [] {
            guard case .number(let x) = row["x"], case .number(let y) = row["y"] else { continue }
            positions[row.fieldID] = .init(x:x,y:y)
        }
        let hits = visible(in:frame).filter { !$0.isFrame && $0.bounds(at:positions[$0.id] ?? $0.center).intersects(rect) }
        return tap ? Set(hits.suffix(1).map(\.id)) : Set(hits.map(\.id))
    }

    private func fits(_ point: CGPoint, frame: String, bounds: CGRect) -> Bool {
        guard abs(point.x) <= 1e6, abs(point.y) <= 1e6 else { return false }
        if frame == "canvas" { return true }
        guard let parent = byID[frame], parent.isFrame, !parent.row.flag("locked") else { return false }
        return parent.rect.contains(bounds)
    }

    private func preview(_ operation: String, _ fields: [String:ComponentJSON],
                         targets: [String:CGRect] = [:]) -> Preview? {
        guard !partial else { return nil }
        var fields = fields
        fields["resource"] = .string(resource)
        fields["boardVersion"] = .string(version)
        let collisions = items.filter { item in
            guard !item.isFrame else { return false }
            let final = targets[item.id] ?? item.rect
            return targets.contains { key, rect in
                key != item.id && !final.intersection(rect).isEmpty
            }
        }
        return Preview(operation:operation,input:.object(fields),overlaps:collisions.map(\.id))
    }

    private static func valid(_ text: String) -> Bool {
        text.utf8.count <= 1000 && !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty &&
            text.unicodeScalars.allSatisfy { $0 == "\n" || !CharacterSet.controlCharacters.contains($0) }
    }

    func create(frame: String, center: CGPoint, shape: String, text: String) -> Preview? {
        let bounds = CGRect(x:center.x-100,y:center.y-100,width:200,height:200)
        guard Self.valid(text), ["square","rectangle","circle","triangle","rhombus"].contains(shape),
              fits(center,frame:frame,bounds:bounds) else { return nil }
        return preview("create",["text":.string(text),"shape":.string(shape),"frame":.string(frame),
                                 "kind":.string(shape == "square" ? "sticky_note" : "shape"),
                                 "x":.number(center.x),"y":.number(center.y)],targets:["new":bounds])
    }

    func edit(id: String, text: String) -> Preview? {
        guard Self.valid(text), let item = byID[id], item.writable, item.title != text else { return nil }
        return preview("edit",["id":.string(id),"text":.string(text),"version":.string(item.row.text("version"))])
    }

    enum Alignment { case grid, left, top, translate(CGSize) }

    /// Group within each parent, keep a stable reading order and use the
    /// largest cell. Never silently drop a locked or out-of-bounds selection.
    func arrange(_ selection: Set<String>, _ alignment: Alignment) -> Preview? {
        let chosen = items.filter { selection.contains($0.id) }
        guard (1...8).contains(selection.count), chosen.count == selection.count,
              chosen.allSatisfy(\.writable) else { return nil }
        let groups = Dictionary(grouping:chosen,by:\.frame)
        var targets = [String:CGRect](), moves = [ComponentJSON]()
        for frame in groups.keys.sorted() {
            let group = (groups[frame] ?? []).sorted {
                ($0.center.y,$0.center.x,$0.id) < ($1.center.y,$1.center.x,$1.id)
            }
            let bounds = group.reduce(CGRect.null) { $0.union($1.rect) }
            let w = group.map(\.size.width).max() ?? 0, h = group.map(\.size.height).max() ?? 0
            var x = bounds.minX, y = bounds.minY
            if case .grid = alignment, let parent = byID[frame] {
                let cols = min(group.count,2), rows = (group.count + 1) / 2
                x = max(parent.rect.minX,min(x, parent.rect.maxX - CGFloat(cols)*(w+24) + 24))
                y = max(parent.rect.minY,min(y, parent.rect.maxY - CGFloat(rows)*(h+24) + 24))
            }
            for (i,item) in group.enumerated() {
                var point = item.center
                switch alignment {
                case .left: point.x = x + item.size.width/2
                case .top: point.y = y + item.size.height/2
                case .translate(let delta): point.x += delta.width; point.y += delta.height
                case .grid:
                    point.x = x + CGFloat(i%2)*(w+24) + w/2
                    point.y = y + CGFloat(i/2)*(h+24) + h/2
                }
                if point == item.center { continue }
                let rect = item.bounds(at:point)
                guard fits(point,frame:frame,bounds:rect) else { return nil }
                targets[item.id] = rect
                moves.append(.object(["id":.string(item.id),"frame":.string(frame),
                    "version":.string(item.row.text("version")),"fromX":.number(item.center.x),
                    "fromY":.number(item.center.y),"x":.number(point.x),"y":.number(point.y)]))
            }
        }
        return moves.isEmpty ? nil : preview("move",["moves":.array(moves)],targets:targets)
    }
}

struct MiroViewport {
    var center = CGPoint.zero
    var zoom: CGFloat = 1

    mutating func fit(_ items: [MiroLayout.Item], in size: CGSize) {
        let rect = items.reduce(CGRect.null) { $0.union($1.rect) }
        guard !rect.isNull else { self = Self(); return }
        center = CGPoint(x:rect.midX,y:rect.midY)
        zoom = max(0.00001,min(3,(size.width-48)/rect.width,(size.height-48)/rect.height))
    }

    func screen(_ point: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(x:(point.x-center.x)*zoom + size.width/2,y:(point.y-center.y)*zoom + size.height/2)
    }

    func board(_ point: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(x:(point.x-size.width/2)/zoom + center.x,y:(point.y-size.height/2)/zoom + center.y)
    }

    mutating func pan(_ offset: CGSize) {
        center.x -= offset.width / zoom
        center.y -= offset.height / zoom
    }
}
