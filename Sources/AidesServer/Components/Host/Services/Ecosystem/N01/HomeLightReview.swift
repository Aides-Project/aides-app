import AidesCore
import Foundation

/// A paired user's assertion about the physical target. Assist exposes logical
/// entities only. This never grants an operation or replaces action approval.
struct HomeLightReview {
    static let version = CJ.int(1)
    static let storageKey = "homeLightReviewPin"
    let confirmed: Bool

    /// Only a new binding save can opt in. The required entry lives inside
    /// the envelope so older hosts cannot accept this as an ordinary edit.
    init?(_ raw: CJ) throws {
        guard let choice = raw["homeLightReview"] else { return nil }
        guard raw["entry"] == nil, raw["kind"] == .string("connector"), raw["enabled"] != .bool(false),
              choice.objectValue?.count == 3, choice["version"] == Self.version,
              choice["entry"] == .string("homeassistant"),
              let reviewed = choice["resources"]?.arrayValue,
              let resources = raw["resources"]?.arrayValue,
              raw["connection"]?.uuid != nil else { throw ComponentAdapterError.denied }
        confirmed = !reviewed.isEmpty
        guard confirmed else { return }
        let operations = Set(raw["operations"]?.strings ?? [])
        guard HomeAssist.enabled("light", in: operations),
              reviewed.count == resources.count, Set(resources.compactMap(\.stringValue)).count == resources.count
        else { throw ComponentAdapterError.denied }
        var singles = Set<String>()
        for (choice, item) in zip(reviewed, resources) {
            guard let text = item.stringValue, let approved = choice.stringValue,
                  text.utf8.elementsEqual(approved.utf8) else { throw ComponentAdapterError.denied }
            let room = try HomeRoom(text)
            for target in room.devices where target.single {
                guard singles.insert(target.id).inserted else { throw ComponentAdapterError.denied }
            }
        }
        guard !singles.isEmpty else { throw ComponentAdapterError.denied }
    }

    /// Stored only alongside the exact binding generation. Never restore a
    /// confirmation by copying settings from a prior account or installation.
    static func pin(binding: ComponentBinding, settings: [String:CJ], account: HostAccount,
                    installation: UUID) throws -> CJ {
        guard binding.enabled, binding.kind == .connector, binding.entry == "homeassistant",
              binding.generation != nil, binding.version > 0,
              binding.component == account.installation.uuidString, account.entry == binding.entry,
              account.declaration == binding.entry, account.method == "oauth", account.origin == EcoN01.origin,
              settings["connection"]?.uuid == account.id, account.endpoint != nil, !account.expired,
              account.scopes.isSuperset(of: ["assist.read", "assist.light"]),
              HomeAssist.enabled("light", in: Set(settings["operations"]?.strings ?? []))
        else { throw ComponentAdapterError.denied }
        var scope = settings
        scope.removeValue(forKey: storageKey)
        return .string(try TaskBasis.fingerprint([
            version, .id(installation), .string(try TaskBasis.fingerprint(binding)),
            .string(try TaskBasis.fingerprint(account)), .object(scope)
        ]))
    }

    static func room(_ resource: String, binding: ComponentBinding, settings: CJ,
                     account: HostAccount, installation: UUID?) throws -> HomeRoom {
        guard let fields = settings.objectValue,
              fields["resources"]?.strings.contains(where: { $0.utf8.elementsEqual(resource.utf8) }) == true
        else { throw ComponentAdapterError.denied }
        let readOnly = try HomeRoom(resource)
        guard let proof = fields[storageKey], let installation,
              let current = try? pin(binding: binding, settings: fields, account: account, installation: installation),
              current == proof else { return readOnly }
        return try HomeRoom(resource, confirmedSingles: Set(readOnly.devices.filter(\.single).map(\.id)))
    }
}
