import AidesCore
import Foundation
import Vapor

extension ServerState {
    func applePageKey(_ id: UUID, operation: String, device: UUID, project: UUID?,
                      page: ComponentBinding, binding: ComponentBinding) throws -> String {
        try TaskBasis.fingerprint([pageGrant(page,binding), id.uuidString, operation, device.uuidString,
                                   project?.uuidString ?? "", String(context.resourceHandoffFloor.timeIntervalSince1970)])
    }
}

extension AidesService {
    /// The translation View owns its transient read and download session.
    /// A cancellation can only retire a lease. It can neither approve work
    /// nor return a result, and never closes an unrelated account or Area.
    func stopTranslation(_ id: UUID, payload p: CJ, device: UUID, page: ComponentBinding,
                         binding: ComponentBinding, state: ServerState) async throws -> CJ {
        try state.requirePairedDevice(device)
        let project = p["project"]?.uuid
        guard p["cancel"] == .bool(true), p["allow"] == nil, p["inspect"] == nil, p["pickup"] == nil,
              p["reviewDigest"] == nil, p["input"] == nil, p["requestID"] == nil,
              let workspace = state.workspaceID, p["workspaceID"] == .id(workspace),
              p["area"] == .id(page.area), p["version"] == .int(page.version), page.kind == .view,
              p["project"] == nil || project != nil,
              [page,binding].allSatisfy({ $0.projects.isEmpty || $0.projects.contains(where:{ $0 == project }) }),
              let name = p["appleOperation"]?.stringValue,
              let settings = state.components.settings[binding.id], let package = state.installed?[binding.component],
              let definition = package.definition(page),
              ["actions","dataSources"].contains(where:{ key in
                  definition[key]?.list.contains(where:{ $0["operation"] == .string(name) }) == true
              }),
              let operation = package.definition(binding)?["operations"]?.list.first(where:{ $0["id"] == .string(name) }),
              let route = AppleRoute.resolve(operation,caller:"view"), route.profile == "apple.translation"
        else { throw Abort(.conflict) }
        if let project { _ = try state.chatArea(page.area,projectID:project) }
        _ = try AppleHost.selection(operation,caller:"view",binding:binding,settings:settings,state:state)
        if route.requiresApproval {
            let row = try state.pageReceipt(id,payload:p,device:device)
            guard row["apple"] == .bool(true), row["device"] == .id(device),
                  row["operation"] == .string(name), let status = row["status"]?.text,
                  status != "waiting" else { throw Abort(.conflict) }
            if status != "dispatching" {
                var response: [String:CJ] = ["status":.string(status)]
                response["appleFailure"] = row["appleFailure"]
                return .object(response)
            }
        }
        let key = try state.applePageKey(id,operation:name,device:device,project:project,page:page,binding:binding)
        do {
            return try await AppleBroker.shared.stopPage(key,request:id,workspace:workspace,in:store).response
        } catch { throw Abort(.conflict) }
    }
}
