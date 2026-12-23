import Foundation

/// The displaying Mac validates the same bounded projection as the host.
/// Coordinates are never inferred from text, URLs or the user's location.
package struct MapPoint: Equatable, Sendable {
    package let latitude, longitude: Double

    package init?(latitude: Double, longitude: Double) {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        self.latitude = latitude
        self.longitude = longitude
    }

    package init?(_ json: ComponentJSON) {
        guard json.objectValue?.count == 2, case .number(let lat) = json["latitude"],
              case .number(let lon) = json["longitude"] else { return nil }
        self.init(latitude: lat, longitude: lon)
    }

    package var json: ComponentJSON {
        .object(["latitude": .number(latitude), "longitude": .number(longitude)])
    }
}

package struct MapPlace: Equatable, Sendable {
    package let name, address: String
    package let point: MapPoint
}

package enum MapProjection: Equatable, Sendable {
    case places([MapPlace])
    case route([MapPoint], meters: Double, seconds: Double)
    case location(MapPoint)
    case opened

    private static func text(_ value: ComponentJSON?, limit: Int) -> String? {
        guard let text = value?.stringValue, text.utf8.count <= limit,
              text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return text
    }

    package static func accepts(operation: String, input: ComponentJSON) -> Bool {
        guard let keys = MapControl.fields[operation], let fields = input.objectValue,
              Set(fields.keys) == Set(keys) else { return false }
        switch operation {
        case "search", "geocode":
            return text(input["query"], limit: 256)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        case "route":
            guard let from = MapPoint(input["from"] ?? .null), let to = MapPoint(input["to"] ?? .null),
                  from != to else { return false }
            return ["walking","driving"].contains(input["mode"]?.stringValue ?? "")
        case "open": return MapPoint(input["to"] ?? .null) != nil
        case "locate": return true
        default: return false
        }
    }

    package init?(operation: String, data: ComponentJSON) {
        guard let count = data.objectValue?.count else { return nil }
        switch operation {
        case "search", "geocode":
            guard count == 1, let rows = data["items"]?.arrayValue, rows.count <= 10 else { return nil }
            var places = [MapPlace]()
            for row in rows {
                guard row.objectValue?.count == 3, let name = Self.text(row["name"], limit: 256),
                      !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let address = Self.text(row["address"], limit: 512),
                      let point = MapPoint(row["point"] ?? .null) else { return nil }
                places.append(MapPlace(name: name, address: address, point: point))
            }
            self = .places(places)
        case "route":
            guard count == 3, let rows = data["points"]?.arrayValue, (2...256).contains(rows.count),
                  case .number(let meters) = data["meters"], (0...50_000_000).contains(meters),
                  case .number(let seconds) = data["seconds"], (0...50_000_000).contains(seconds)
            else { return nil }
            let points = rows.compactMap(MapPoint.init)
            guard points.count == rows.count else { return nil }
            self = .route(points, meters: meters, seconds: seconds)
        case "locate":
            guard count == 1, let point = MapPoint(data["point"] ?? .null) else { return nil }
            self = .location(point)
        case "open":
            guard count == 1, data["opened"] == .bool(true) else { return nil }
            self = .opened
        default: return nil
        }
    }
}

/// A map is a whole surface. Data and user selections belong to this
/// transient control, never to scripts, page defaults or generic results.
package enum MapControl {
    package static let profile = "apple.maps"
    package static let fields = ["search": ["query"], "geocode": ["query"],
                                 "locate": [], "route": ["from","to","mode"], "open": ["to"]]

    package static func declared(_ page: ComponentJSON) -> Bool {
        page["layout"]?.arrayValue?.first?["type"] == .string("map")
    }

    static func validate(_ node: ComponentJSON, page: ComponentJSON) throws {
        let error = StorageError("layout: invalid map")
        guard page["presentationVersion"] == .number(4), page["layout"] == .array([node]),
              let body = node.objectValue, Set(body.keys).isSubset(of: ["type","title","accessibility"]),
              node["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
              ["configuration","navigation","target","refresh","size"].allSatisfy({ page[$0] == nil }),
              page["dataSources"] == nil || page["dataSources"] == .array([]),
              let actions = page["actions"]?.arrayValue, !actions.isEmpty else { throw error }
        var names = Set<String>(), keys = Set<String>()
        for action in actions {
            guard let id = action["id"]?.stringValue, let fields = fields[id],
                  names.insert(id).inserted, action["operation"] == .string(id),
                  action["input"] == .object(Dictionary(uniqueKeysWithValues: fields.map {
                      ($0, .string("$state." + $0))
                  })) else { throw error }
            keys.formUnion(fields)
        }
        guard page["state"] == .object(Dictionary(uniqueKeysWithValues: keys.map { ($0,.string("")) }))
        else { throw error }
    }
}
