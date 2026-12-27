import AidesCore
import Foundation

/// Non-Codable grant for a native service approval or one-shot reply. The
/// mutable provider policy is independent of the page's binding generation.
struct ServiceDisplayUse: Sendable {
    let bindingID: UUID
    let operation: CJ
    let resource: String?
    let grant: DataPurposeGrant
    private let botPin: BotPagePin?
    private let memberEpoch: UUID?

    init(_ operation: CJ, binding: ComponentBinding, input: CJ, in state: ServerState) throws {
        let resource = input["resource"]?.stringValue
        guard let live = try DataPurposePolicy.grant(for: operation, binding: binding, state: state, resource: resource),
              live.permits(.display, current: live.sources) else { throw ComponentAdapterError.denied }
        self.bindingID = binding.id
        memberEpoch = state.componentEpoch(binding)
        botPin = BotPagePin(entry: binding.entry, connector: binding.id, operation: operation["id"]?.text ?? "",
                            access: state.context.botPages)
        self.operation = operation
        self.resource = resource
        grant = live.restricted(to: [.display])
    }

    func validResult(_ result: CJ, in state: ServerState) -> Bool {
        guard valid(in: state) else { return false }
        guard let profile = operation["execution"]?["profile"]?["id"]?.stringValue,
              profile == "telegram" || profile == "discord" else { return true }
        return state.context.botPages.permits(result, operation: operation["id"]?.text ?? "",
                                              connector: bindingID, now: .now)
    }

    func valid(in state: ServerState) -> Bool {
        guard botPin?.valid(in: state.context.botPages) != false,
              let binding = try? state.activeBinding(bindingID), memberEpoch == state.componentEpoch(binding),
              let name = operation["id"]?.stringValue,
              state.components.settings[bindingID]?["operations"]?.strings.contains(name) == true,
              state.installed?[binding.component]?.definition(binding)?["operations"]?.list.contains(operation) == true,
              let live = try? DataPurposePolicy.grant(for: operation, binding: binding, state: state, resource: resource)
        else { return false }
        return grant.sources == live.sources && grant.permits(.display, current: live.sources) &&
            live.permits(.display, current: live.sources)
    }
}

/// A mixed native result cannot inherit a more permissive grant from one
/// input. Retain every original lease (not merely the fingerprints), so a
/// consumer can check all sources again immediately before returning data.
/// Never encode this authority in a component payload or workspace row.
struct ServiceDisplayReport: Sendable {
    let sources: [ServiceDisplayUse]
    let grant: DataPurposeGrant
    private let project: UUID?
    private let host: UUID?
    private let areaEpoch: UUID?

    init(_ uses: [ServiceDisplayUse], in state: ServerState, project: UUID? = nil) throws {
        guard (1...32).contains(uses.count), let first = uses.first,
              let owner = try? state.activeBinding(first.bindingID) else { throw ComponentAdapterError.denied }
        host = state.devices?.host
        areaEpoch = state.componentEpoch(owner)
        sources = uses
        grant = DataPurposeGrant.combining(uses.map(\.grant)).restricted(to: [.display])
        self.project = project
        guard valid(in: state) else { throw ComponentAdapterError.denied }
    }

    func valid(in state: ServerState) -> Bool {
        guard let first = sources.first, let owner = try? state.activeBinding(first.bindingID),
              host == state.devices?.host, areaEpoch == state.componentEpoch(owner),
              (try? state.chatArea(owner.area, projectID: project)) == owner.area,
              grant.permits(.display, current: grant.sources) else { return false }
        return sources.allSatisfy { source in
            guard let binding = try? state.activeBinding(source.bindingID),
                  binding.area == owner.area, binding.component == owner.component,
                  binding.projects.isEmpty || project.map(binding.projects.contains) == true,
                  let execution = source.operation["execution"],
                  execution["capability"] == .string("service"), execution["action"] == .string("read"),
                  let effects = source.operation["effects"]?.strings,
                  effects.contains("read"), Set(effects).isSubset(of: ["read", "outbound"]),
                  source.operation["availability"]?.strings.contains("view") == true,
                  source.valid(in: state) else { return false }
            return true
        }
    }
}

extension ServerState {
    /// Revocation removes the material, not just its UI affordance. A later
    /// permission change cannot reinstate old links, exports or page results.
    mutating func pruneServicePreviews() {
        pruneKnowledgeFavorites()
        pruneMetImages()
        pruneBloggerTiles()
        pruneHubSpotCounters()
        for (id, offer) in context.contactOffers where (try? offer.check(in: self)) == nil {
            context.contactOffers[id] = nil
        }
        for (key, permit) in context.serviceLinks where permit.expires <= .now ||
            components.receipts[key] == nil || !permit.display.valid(in: self) {
            context.serviceLinks[key] = nil
        }
        for (key, permit) in context.comparisonExports where components.receipts[key] == nil || !permit.valid(in: self) {
            context.comparisonExports[key] = nil
        }
        for (key, result) in context.pageResults where result.expires <= .now ||
            result.serviceView?.validResult(result.data, in: self) == false ||
            (result.serviceView != nil && components.receipts[key] == nil) {
            context.pageResults[key] = nil
        }
    }
}
