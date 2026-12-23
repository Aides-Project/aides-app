import AidesCore
import CryptoKit
import Foundation

enum AppleMapAction: Equatable, Sendable {
    case authorizeLocation
    case search(String, addressesOnly: Bool)
    case route(MapPoint, MapPoint, walking: Bool)
    case locate
    case open(MapPoint)

    init(_ call: AppleInvocation) throws {
        guard !call.authorization, call.profile == MapControl.profile,
              let route = AppleRoute.resolve(profile: call.profile, operation: call.operation),
              route.callers.contains(call.caller), route.requiresApproval == call.mutation,
              MapProjection.accepts(operation: call.operation, input: call.input)
        else { throw AppleFailure.invalid }
        // Even the three read-only Maps operations require an interactive
        // approval. A chat read is exclusively for a native map card.
        guard call.approver != nil, AppleMapGrant.includes(call) else { throw AppleFailure.unauthorized }
        let data = call.input
        switch call.operation {
        case "search", "geocode":
            guard let query = data["query"]?.stringValue else { throw AppleFailure.invalid }
            self = .search(query, addressesOnly: call.operation == "geocode")
        case "route":
            guard let from = MapPoint(data["from"] ?? .null), let to = MapPoint(data["to"] ?? .null)
            else { throw AppleFailure.invalid }
            self = .route(from, to, walking: data["mode"] == .string("walking"))
        case "locate": self = .locate
        case "open":
            guard let to = MapPoint(data["to"] ?? .null) else { throw AppleFailure.invalid }
            self = .open(to)
        default: throw AppleFailure.unsupported
        }
    }
}

/// Maps has no stored collection. The broker's live lease grants access,
/// this selector additionally binds the device, generation and action set.
/// It contains neither map data nor a reference to the user's position.
enum AppleMapGrant {
    static let actions = ["search", "geocode", "route", "locate", "open"]

    static func selection(_ request: AppleSourceRequest) throws -> AppleSourceSelection {
        let call = request.invocation
        let chosen = Set(request.actions)
        guard call.authorization, !call.mutation, call.resource.isEmpty, call.caller == "view",
              call.operation == "selectSource", call.profile == MapControl.profile,
              chosen.count == request.actions.count, !chosen.isEmpty, chosen.isSubset(of: actions),
              call.input == .object(["actions": .array(request.actions.map(ComponentJSON.string))])
        else { throw AppleFailure.invalid }
        let mask = actions.map { chosen.contains($0) ? "1" : "0" }.joined()
        return AppleSourceSelection(resourceID: handle(call, mask), label: L10n.text("Apple Maps"))
    }

    static func includes(_ call: AppleInvocation) -> Bool {
        let mask = String(call.resource.prefix(actions.count))
        return mask.count == actions.count && mask.allSatisfy { $0 == "1" || $0 == "0" } &&
            zip(actions, mask).contains { $0 == call.operation && $1 == "1" } &&
            call.resource == handle(call, mask)
    }

    private static func handle(_ call: AppleInvocation, _ mask: String) -> String {
        let ids = [call.workspace, call.area, call.target, call.installation, call.binding, call.generation]
        let scope = ([call.profile, mask] + ids.map(\.uuidString) + [call.component]).joined(separator: "|")
        return mask + "." + SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct AppleMapCandidate: Sendable {
    let name, address: String
    let point: MapPoint
}

enum AppleMapReply: Sendable {
    case authorized
    case places([AppleMapCandidate])
    case route([MapPoint], meters: Double, seconds: Double)
    case location(MapPoint)
    case opened

    func projection(for operation: String) throws -> ComponentJSON {
        let data: ComponentJSON
        switch self {
        case .authorized: throw AppleFailure.invalid
        case .places(let items):
            data = .object(["items": .array(items.prefix(10).map {
                .object(["name": .string($0.name), "address": .string($0.address), "point": $0.point.json])
            })])
        case .route(let points, let meters, let seconds):
            guard (2...256).contains(points.count) else { throw AppleFailure.unavailable }
            data = .object(["points": .array(points.map(\.json)), "meters": .number(meters), "seconds": .number(seconds)])
        case .location(let point): data = .object(["point": point.json])
        case .opened: data = .object(["opened": .bool(true)])
        }
        guard MapProjection(operation: operation, data: data) != nil else { throw AppleFailure.unavailable }
        return data
    }
}
