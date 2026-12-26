import AidesCore
import Foundation

/// Pin the native action, installation generation and connector in addition to
/// the page's host-issued approval. Rebuild this route before each use.
struct MetPreviewRoute: Equatable {
    let epoch: UUID
    let chatProject: UUID?
    let generation: UUID
    let connector: ComponentJSON
    let payload: [String: ComponentJSON]

    @MainActor
    init?(client: ComponentClient, workspaceID: UUID, binding: ComponentJSON, action: ComponentJSON,
          approval: UUID, detail: MetPreviewDetail) {
        guard action.fieldID == "object", action.text("operation") == "object", binding.text("entry") == "met",
              client.areaEnabled, let area = client.area, client.catalog?["workspaceID"] == .string(workspaceID.uuidString),
              let page = UUID(uuidString: binding.fieldID), let version = binding["version"]?.intValue, version > 0,
              let op = client.nativeHostOperation(action, page: binding), op["connection"] == nil,
              op["availability"] == .array([.string("view")]), Set(op.strings("effects")) == ["read", "outbound"],
              let execution = op["execution"], execution.text("capability") == "service",
              execution.text("action") == "read", execution["profile"]?.fieldID == "met",
              let package = client.installations.first(where: { $0["id"] == binding["installation"] }),
              package["manifest"]?.fieldID == "art", client.isMember(package), package.canJoinArea,
              package["connectors"]?["met"]?["purposeUses"]?.strings("object").contains("display") == true,
              let generation = UUID(uuidString: package.text("generation")),
              let connector = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              connector.text("entry") == "met",
              connector["dataPurposes"] == nil || connector.strings("dataPurposes").contains("display")
        else { return nil }
        for item in [binding, connector] {
            if let expiry = item["expires"]?.intValue, Double(expiry) <= Date.now.timeIntervalSince1970 { return nil }
        }
        let project = client.project ?? (client.chatProjectContains(binding) ? client.chatProject : nil)
        guard binding.items("projects").isEmpty ||
                project.map({ binding.strings("projects").contains($0.uuidString) }) == true else { return nil }
        var fields: ComponentClient.Payload = [
            "workspaceID": .string(workspaceID.uuidString), "binding": .string(page.uuidString),
            "version": .number(Double(version)), "area": .string(area.uuidString),
            "approval": .string(approval.uuidString), "objectID": .string(detail.objectID)
        ]
        fields["project"] = project.map { .string($0.uuidString) }
        self.payload = fields
        self.generation = generation
        self.connector = connector
        self.epoch = client.epoch
        self.chatProject = client.chatProject
    }
}

extension MetPreview {
    static func approved(workspace: Workspace, client: ComponentClient, binding: ComponentJSON,
                         action: ComponentJSON, result: ComponentJSON, approval: ComponentJSON?) -> MetPreview? {
        guard action.fieldID == "object", !workspace.isPreview, let session = ChatSession(workspace),
              session.device != nil, session.lease != nil, let workspaceID = workspace.currentWorkspaceID,
              let key = approval?.stringValue.flatMap(UUID.init(uuidString:)),
              let detail = MetPreviewDetail(result) else { return nil }
        let revision = workspace.connectionRevision
        func route() -> MetPreviewRoute? {
            MetPreviewRoute(client: client, workspaceID: workspaceID, binding: binding,
                            action: action, approval: key, detail: detail)
        }
        guard let original = route() else { return nil }
        return MetPreview(detail: detail, active: {
            revision == workspace.connectionRevision && workspaceID == workspace.currentWorkspaceID &&
                session == ChatSession(workspace) && route() == original
        }, request: {
            // pageRequest adds general page capabilities. This endpoint accepts
            // only the receipt-bound fields and uses the same authenticated lease.
            try await client.request("metImage", original.payload)
        })
    }
}
