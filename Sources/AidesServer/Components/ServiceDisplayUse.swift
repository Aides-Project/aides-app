import AidesCore
import Foundation

/// Non-Codable grant for a native service approval or one-shot reply. The
/// mutable provider policy is independent of the page's binding generation.
struct ServiceDisplayUse: Sendable {
    let bindingID: UUID
    let operation: CJ
    let resource: String?
    let grant: DataPurposeGrant

    init(_ operation: CJ, binding: ComponentBinding, input: CJ, in state: ServerState) throws {
        let resource = input["resource"]?.stringValue
        guard let live = try DataPurposePolicy.grant(for: operation, binding: binding, state: state, resource: resource),
              live.permits(.display, current: live.sources) else { throw ComponentAdapterError.denied }
        self.bindingID = binding.id
        self.operation = operation
        self.resource = resource
        grant = live.restricted(to: [.display])
    }

    func valid(in state: ServerState) -> Bool {
        guard let binding = try? state.activeBinding(bindingID),
              let name = operation["id"]?.stringValue,
              state.components.settings[bindingID]?["operations"]?.strings.contains(name) == true,
              state.installed?[binding.component]?.definition(binding)?["operations"]?.list.contains(operation) == true,
              let live = try? DataPurposePolicy.grant(for: operation, binding: binding, state: state, resource: resource)
        else { return false }
        return grant.sources == live.sources && grant.permits(.display, current: live.sources) &&
            live.permits(.display, current: live.sources)
    }
}
