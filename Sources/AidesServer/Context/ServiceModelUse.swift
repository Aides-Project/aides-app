import AidesCore
import Foundation

/// Server-created at human review, held only by the live private turn.
/// An approval names one operation and one resource, never a second tool.
struct ServiceModelUse: Sendable {
    let receipt: UUID
    let operation: CJ
    let resource: String?
    let grant: DataPurposeGrant

    static func eligible(_ operation: CJ, binding: ComponentBinding, state: ServerState,
                         basis: TaskBasis?, settings: CJ) -> Bool {
        guard let execution = operation["execution"],
              DataPurposePolicy.managed(execution) || LocalDatasetUse.applies(binding, in: state) else { return true }
        let resources: [String?] = operation["resources"]?.list.isEmpty == false
            ? AppleSourceGrant.ordinaryResources(settings).map { Optional($0) } : [nil]
        return resources.contains { resource in
            guard let live = try? DataPurposePolicy.grant(for: operation, binding: binding,
                                                        state: state, resource: resource) else { return false }
            // Discovery for the human picker has no frozen model yet.
            guard let basis else {
                return [true, false].contains { local in
                    (try? CloudBoundary.validateModelUse(live, current: live, local: local)) != nil
                }
            }
            return (try? validate(live, current: live, basis: basis, binding: binding)) != nil
        }
    }

    private static func validate(_ pinned: DataPurposeGrant, current: DataPurposeGrant,
                                 basis: TaskBasis, binding: ComponentBinding) throws {
        let local = basis.target.provider.isLocal
        guard basis.selectedConnectors?.contains(binding.id) == true,
              local || binding.eligible else { throw ComponentAdapterError.denied }
        _ = try DataPurposePolicy.modelPurposes(basis)
        try CloudBoundary.validateModelUse(pinned, current: current, local: local,
                                           reviewing: !local && basis.reviewer != nil)
    }

    init(receipt: UUID, operation: CJ, input: CJ, request: ContextRequest,
         binding: ComponentBinding, state: ServerState) throws {
        let resource = input["resource"]?.stringValue
        guard let basis = request.basis, request.handoffDigest == nil, request.sensitiveReply == nil,
              request.projectWork == nil, request.scope.areaID == binding.area,
              let live = try DataPurposePolicy.grant(for: operation, binding: binding, state: state, resource: resource)
        else { throw ComponentAdapterError.denied }
        try Self.validate(live, current: live, basis: basis, binding: binding)
        // Inspect unescaped values and credential field names before displaying
        // the exact arguments for approval. The host supplies all credentials.
        guard try AgentProjection.localResult(input) == input else { throw ComponentAdapterError.denied }
        try CloudBoundary.validate(String(decoding: JSONEncoder.sortedComponent(input), as: UTF8.self), local: true)
        self.receipt = receipt
        self.operation = operation
        self.resource = resource
        grant = try live.restricted(to: DataPurposePolicy.modelPurposes(basis))
    }

    func check(_ binding: ComponentBinding, basis: TaskBasis, in state: ServerState) throws {
        guard let package = state.installed?[binding.component],
              let name = operation["id"]?.stringValue,
              package.definition(binding)?["operations"]?.list.contains(operation) == true,
              state.components.settings[binding.id]?["operations"]?.strings.contains(name) == true,
              let live = try DataPurposePolicy.grant(for: operation, binding: binding, state: state, resource: resource)
        else { throw ComponentAdapterError.denied }
        try Self.validate(grant, current: live, basis: basis, binding: binding)
    }
}
