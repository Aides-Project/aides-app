import AidesCore
import Foundation

/// Only plain text is sent to native views. Never load HTML in a web view,
/// resolve a link, or use a remote image / attachment from a board item.
enum MiroText {
    static func plain(_ html: String, limit: Int = 2000) throws -> String {
        guard html.utf8.count <= 32_768 else { throw ComponentAdapterError.limit }
        var text = html.replacingOccurrences(of: #"(?i)<(?:br\s*/?|/p|/li)>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
        for (entity, replacement) in [("&lt;","<"),("&gt;",">"),("&quot;","\""),("&#39;","'"),("&nbsp;"," "),("&amp;","&")] {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        let clean = text.unicodeScalars.filter { $0 == "\n" || !CharacterSet.controlCharacters.contains($0) }
        return String(String(clean).trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.prefix(limit))
    }

    static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\n", with: "<br>")
    }
}

struct MiroItem: Sendable {
    let id: String
    let kind: String
    let frame: String
    let width: Double
    let height: Double
    let rotation: Double
    let local: MiroPoint
    let center: MiroPoint
    let locked: Bool
    let version: String
    let raw: CJ
    let row: CJ

    static func parent(_ raw: CJ) throws -> String {
        guard let parent = raw["parent"], parent != .null else { return "canvas" }
        if parent["id"] == .null { return "canvas" }
        return try MiroScope.id(parent["id"])
    }

    init(_ raw: CJ, scope: MiroScope, parent: MiroItem?) throws {
        let id = try MiroScope.id(raw["id"]), frame = try Self.parent(raw)
        let relative = frame == "canvas" ? "canvas_center" : "parent_top_left"
        guard let kind = raw["type"]?.stringValue, ["frame","shape","sticky_note"].contains(kind),
              (parent?.id ?? "canvas") == frame, parent == nil || (parent?.kind == "frame" && kind != "frame"),
              let position = raw["position"], (position["origin"] ?? .string("center")) == .string("center"),
              (position["relativeTo"] ?? .string(relative)) == .string(relative),
              case .number(let width) = raw["geometry"]?["width"], width > 0, width <= 1_000_000,
              case .number(let height) = raw["geometry"]?["height"], height > 0, height <= 1_000_000,
              case .number(let rotation) = raw["geometry"]?["rotation"] ?? .int(0), abs(rotation) <= 360,
              kind != "frame" || rotation == 0,
              raw["isLocked"] == nil || raw["isLocked"]?.boolValue != nil,
              raw["locked"] == nil || raw["locked"]?.boolValue != nil
        else { throw ComponentAdapterError.invalid }
        let local = try MiroPoint(position)
        let center = try MiroPoint(x: local.x + (parent?.topLeftX ?? 0), y: local.y + (parent?.topLeftY ?? 0))
        let locked = raw["isLocked"] == .bool(true) || raw["locked"] == .bool(true) || parent?.locked == true
        let version = try scope.digest(.array([Self.revision(raw), .string(parent?.version ?? "canvas")]))
        let title = try MiroText.plain(raw["data"]?[kind == "frame" ? "title" : "content"]?.stringValue ?? "")
        var values: [String:CJ] = [
            "id":.string(id), "kind":.string(kind), "frame":.string(frame), "version":.string(version),
            "x":.number(center.x), "y":.number(center.y), "localX":.number(local.x), "localY":.number(local.y),
            "origin":.string("center"), "relativeTo":.string(relative), "width":.number(width),
            "height":.number(height), "rotation":.number(rotation), "locked":.bool(locked),
            "editable":.bool(!locked && kind != "frame" && rotation == 0), "title":.string(title),
            "link":.string(scope.link(id))
        ]
        if let shape = raw["data"]?["shape"]?.stringValue, shape.wholeMatch(of: /[a-zA-Z_0-9]{1,80}/) != nil {
            values["shape"] = .string(shape)
        }
        if let fill = raw["style"]?["fillColor"]?.stringValue {
            let colors = ["yellow":"#FFF9B1","light_yellow":"#FFF9B1","orange":"#FF9D48","pink":"#FFB9D7",
                          "green":"#D5F692","blue":"#A6CCF5","light_blue":"#A6CCF5","violet":"#D0BCFF"]
            if let color = colors[fill] { values["color"] = .string(color) }
            else if fill.wholeMatch(of: /#[A-Fa-f0-9]{6}/) != nil { values["color"] = .string(fill) }
        }
        self.id = id
        self.kind = kind
        self.frame = frame
        self.local = local
        self.center = center
        self.width = width
        self.height = height
        self.rotation = rotation
        self.locked = locked
        self.version = version
        self.raw = raw
        row = .object(values)
    }

    // Do not include provider links, user profiles or ephemeral metadata in
    // revision checks. Compare rich content and style before projecting text.
    static func revision(_ raw: CJ) -> CJ {
        .object((raw.objectValue ?? [:]).filter {
            ["id","type","position","geometry","parent","data","style","modifiedAt","locked","isLocked"].contains($0.key)
        })
    }

    var topLeftX: Double { center.x - width / 2 }
    var topLeftY: Double { center.y - height / 2 }

    func localTarget(_ target: MiroPoint, width: Double, height: Double) throws -> MiroPoint {
        let local = try MiroPoint(x: target.x - topLeftX, y: target.y - topLeftY)
        guard kind == "frame", !locked, local.x >= width / 2, local.y >= height / 2,
              local.x <= self.width - width / 2, local.y <= self.height - height / 2
        else { throw ComponentAdapterError.conflict }
        return local
    }
}
