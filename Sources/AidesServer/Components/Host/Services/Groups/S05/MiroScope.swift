import AidesCore
import Foundation

/// A token belongs to a single Miro team. A board URL, team name or user
/// email is never authority to read another board.
struct MiroScope: Sendable {
    static let origin = "https://api.miro.com"
    static let routes: [ServiceRoute] = {
        func route(_ name: String, _ fields: Set<String>, _ action: String = "read") -> ServiceRoute {
            ServiceRoute(profile: "miro", operation: name, action: action, origin: origin,
                endpoint: .official(origin), methods: ["oauth"], scopes: action == "read" ? ["read"] : ["read","write"],
                callers: name == "count" ? ["view","widget"] : ["view"],
                inputs: fields.union(["resource"]), uses: [.display])
        }
        return [
            route("board", []), route("count", ["frame"]),
            route("create", ["boardVersion","frame","kind","shape","text","x","y"], "create"),
            route("edit", ["boardVersion","id","version","text"], "update"),
            route("move", ["boardVersion","moves"], "update")
        ]
    }()

    let operation: String
    let input: CJ
    let resource: String
    let subject: String
    let binding: String
    let team: String
    let board: String
    let moves: [MiroMove]
    var path: [String] { ["v2", "boards", board] }
    var link: String { "https://miro.com/app/board/" + board + "/" }
    func link(_ id: String) -> String { link + "?moveToWidget=" + id }

    init(_ operation: String, input: CJ, selector: String?, settings: CJ, caller: String,
         scopes: Set<String>, subject: String, binding: String) throws {
        guard let resource = selector, input["resource"] == .string(resource),
              settings["resources"]?.strings.contains(resource) == true,
              settings["resourcePurposes"] == nil || settings["resourcePurposes"]?[resource]?.strings.contains("display") == true,
              let route = Self.routes.first(where: { $0.operation == operation }),
              let fields = input.objectValue, Set(fields.keys) == route.inputs, route.callers.contains(caller),
              route.scopes.isSubset(of: scopes), scopes.isSubset(of: ["read","write"]),
              let parsed = resource.wholeMatch(of: /miro\.([1-9][0-9]{0,23})\.([A-Za-z0-9_-]{1,64}={0,2})/),
              subject.wholeMatch(of: /[1-9][0-9]{0,23}:[1-9][0-9]{0,23}/) != nil,
              subject.hasPrefix(parsed.1 + ":")
        else { throw ComponentAdapterError.denied }
        self.resource = resource
        self.operation = operation
        self.input = input
        self.subject = subject
        self.binding = binding
        team = String(parsed.1)
        board = String(parsed.2)
        moves = operation == "move" ? try MiroMove.decode(input) : []
        if fields["boardVersion"] != nil { _ = try Self.version(input["boardVersion"]) }
        if fields["frame"] != nil { _ = try Self.frame(input["frame"]) }
        if operation == "edit" {
            _ = try Self.id(input["id"])
            _ = try Self.version(input["version"])
        }
        if fields["text"] != nil {
            guard let text = input["text"]?.stringValue, text.utf8.count <= 1000,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  text.unicodeScalars.allSatisfy({ $0 == "\n" || !CharacterSet.controlCharacters.contains($0) })
            else { throw ComponentAdapterError.invalid }
        }
        if operation == "create" {
            let sticky = input["kind"] == .string("sticky_note")
            guard sticky || input["kind"] == .string("shape"), let shape = input["shape"]?.stringValue,
                  sticky ? shape == "square" : ["rectangle","circle","triangle","rhombus"].contains(shape)
            else { throw ComponentAdapterError.invalid }
            _ = try MiroPoint(input)
        }
    }

    static func id(_ value: CJ?) throws -> String {
        guard let id = value?.stringValue, id.wholeMatch(of: /[1-9][0-9]{0,23}/) != nil
        else { throw ComponentAdapterError.invalid }
        return id
    }

    static func frame(_ value: CJ?) throws -> String {
        value == .string("canvas") ? "canvas" : try id(value)
    }

    static func version(_ value: CJ?) throws -> String {
        guard let version = value?.stringValue, version.wholeMatch(of: /[a-f0-9]{64}/) != nil
        else { throw ComponentAdapterError.invalid }
        return version
    }

    func digest(_ value: CJ) throws -> String {
        try TaskBasis.fingerprint([.string(binding), .string(subject), .string(resource), value] as [CJ])
    }
}

struct MiroPoint: Sendable, Equatable {
    let x: Double
    let y: Double

    init(_ value: CJ, prior: Bool = false) throws {
        guard case .number(let x) = value[prior ? "fromX" : "x"],
              case .number(let y) = value[prior ? "fromY" : "y"]
        else { throw ComponentAdapterError.invalid }
        try self.init(x: x, y: y)
    }

    init(x: Double, y: Double) throws {
        guard abs(x) <= 1_000_000, abs(y) <= 1_000_000 else { throw ComponentAdapterError.invalid }
        self.x = x
        self.y = y
    }
}

struct MiroMove: Sendable, Equatable {
    let id: String
    let frame: String
    let version: String
    let from: MiroPoint
    let to: MiroPoint

    static func decode(_ input: CJ) throws -> [Self] {
        guard let rows = input["moves"]?.arrayValue, (1...8).contains(rows.count)
        else { throw ComponentAdapterError.invalid }
        var seen = Set<String>()
        return try rows.map { row in
            let id = try MiroScope.id(row["id"])
            let from = try MiroPoint(row, prior: true), to = try MiroPoint(row)
            guard row.objectValue?.count == 7, from != to, seen.insert(id).inserted
            else { throw ComponentAdapterError.invalid }
            return try Self(id: id, frame: MiroScope.frame(row["frame"]), version: MiroScope.version(row["version"]),
                            from: from, to: to)
        }
    }
}
