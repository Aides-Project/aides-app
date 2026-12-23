import AidesCore
import Foundation

/// The final selection is short-lived and non-replayable. The digest binds
/// the exact paired device, area, connection epoch and item without storing a
/// provider identifier or filename in the transient setup inventory.
struct GoogleDriveChoiceLease: Sendable {
    let connection: UUID
    let fingerprint: String
    let expires = ContinuousClock.now + .seconds(900)

    init(in state: ServerState, account: HostAccount, device: UUID, area: UUID, id: String) throws {
        guard let generation = state.installed?[account.installation.uuidString]?.generation,
              GoogleDriveItem.valid(id) else { throw ComponentAdapterError.denied }
        connection = account.id
        let epoch = try state.connectionLease(account.id)
        fingerprint = try TaskBasis.fingerprint([
            account.workspace.uuidString,account.installation.uuidString,generation.uuidString,
            device.uuidString,area.uuidString,state.components.areaEpochs?[area]?.uuidString ?? "",
            account.id.uuidString,account.generation.uuidString,epoch.uuidString,id
        ])
    }
}

extension ServerState {
    mutating func requireDriveChoice(_ fields: [String:CJ], binding: ComponentBinding, device: UUID) throws {
        guard binding.entry == "googledrive", binding.enabled else { return }
        guard !binding.eligible, let id = fields["connection"]?.uuid, let row = components.connections[id],
              let resource = fields["resources"]?.strings.first,
              fields["resources"] == .array([.string(resource)]), let operations = fields["operations"]?.arrayValue,
              fields["directoryID"] == nil, fields["slots"] == nil, fields["dataset"] == nil
        else { throw ComponentAdapterError.denied }
        let account = try HostAccount.decode(row)
        try GoogleDriveService.requireView(account)
        guard account.installation.uuidString == binding.component, account.id == id else {
            throw ComponentAdapterError.denied
        }
        let expected = try GoogleDriveChoiceLease(in:self,account:account,device:device,area:binding.area,id:resource)
        guard let lease = context.driveChoices.removeValue(forKey:expected.fingerprint), lease.expires > .now
        else { throw ComponentAdapterError.denied }
        for operation in operations {
            guard let name = operation.stringValue else { throw ComponentAdapterError.denied }
            if let route = GoogleDriveService.routes.first(where:{ $0.operation == name }) {
                guard route.scopes.isSubset(of:account.scopes) else { throw ComponentAdapterError.denied }
            } else {
                guard name == "list" || name == "read" && account.scopes.contains("drive.write")
                else { throw ComponentAdapterError.denied }
            }
        }
        for (role,file) in try HostFileSelection.grants(.object(fields)) {
            guard file.resource == resource, file.binding == binding.id, file.target == devices?.host,
                  (role == "source" && account.scopes.contains("drive.write") && file.actions.isSubset(of:["list","read"])) ||
                  (role == "output" && account.scopes.contains("drive.read") && file.actions == ["create"])
            else { throw ComponentAdapterError.denied }
        }
    }
}
