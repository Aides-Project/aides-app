import AidesCore
import Foundation
import Vapor

extension OperationGateway {
    /// Older clients load this index while opening Area settings. Keep that
    /// path usable without disclosing archived fields or accepting any edits.
    func manageShares(_ p: CJ, device: UUID, service: AidesService) async throws -> CJ {
        let area = try p.identifier("area")
        let action = try p.field("action")
        guard p["project"] == nil else { throw Abort(.forbidden) }
        return try await service.store.inspect { state, _ in
            let subject = try policy.page(device, in: state)
            if p["workspaceID"] != nil, p["workspaceID"]?.uuid != subject.workspace {
                throw Abort(.conflict)
            }
            try state.requireArea(area)
            guard action == "shares", p["share"] == nil else {
                throw Abort(.gone, reason: "Timed field sharing has been retired. Update Aides to search the workspace.")
            }
            try p.fields("action workspaceID area share offset", "shares")
            guard p["offset"] == nil else { throw Abort(.badRequest) }
            return .object(["available": .array([]), "outgoing": .array([]), "incoming": .array([]),
                            "revision": .int(state.contextRevision ?? 0)])
        }
    }
}
