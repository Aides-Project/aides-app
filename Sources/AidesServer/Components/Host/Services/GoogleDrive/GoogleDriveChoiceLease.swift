import AidesCore
import Foundation

/// The final selection is short-lived and non-replayable. The digest binds
/// the exact paired device, area, connection epoch and item without storing a
/// provider identifier or filename in the transient setup inventory.
struct GoogleDriveChoiceLease: Sendable {
    let connection: UUID
    let fingerprint: String
    let directory: Bool
    var officeEditable: Bool? = nil
    var officeRevision: Int? = nil
    let expires = ContinuousClock.now + .seconds(900)

    /// Device IDs can survive re-pairing. A selection from an earlier
    /// authenticated session must never authorize a later binding.
    static func session(in state: ServerState, account: HostAccount, device: UUID) throws -> String {
        try TaskBasis.fingerprint(state.tokenOwners.filter { $0.value == device || $0.value == account.owner })
    }

    static func key(in state: ServerState, account: HostAccount, device: UUID, area: UUID, id: String) throws -> String {
        guard let generation = state.installed?[account.installation.uuidString]?.generation,
              GoogleDriveItem.valid(id) else { throw ComponentAdapterError.denied }
        let epoch = try state.connectionLease(account.id)
        return try TaskBasis.fingerprint([
            account.workspace.uuidString,account.installation.uuidString,generation.uuidString,
            device.uuidString,area.uuidString,state.componentEpoch(account.installation.uuidString, in: area)?.uuidString ?? "",
            account.id.uuidString,account.generation.uuidString,epoch.uuidString,
            session(in:state,account:account,device:device),id
        ])
    }
}

extension ServerState {
    mutating func requireDriveChoice(_ fields: [String:CJ], binding: ComponentBinding, device: UUID) throws {
        guard binding.enabled else { return }
        if let product = GoogleOfficeFile(rawValue:binding.entry) {
            return try requireOfficeChoice(fields,binding:binding,product:product,device:device)
        }
        guard binding.entry == "googledrive" else { return }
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
        let expected = try GoogleDriveChoiceLease.key(in:self,account:account,device:device,area:binding.area,id:resource)
        guard let lease = context.driveChoices.removeValue(forKey:expected), lease.expires > .now
        else { throw ComponentAdapterError.denied }
        for operation in operations {
            guard let name = operation.stringValue else { throw ComponentAdapterError.denied }
            guard lease.directory || !["upload","read"].contains(name) else { throw ComponentAdapterError.denied }
            if let route = GoogleDriveService.routes.first(where:{ $0.operation == name }) {
                guard route.scopes.isSubset(of:account.scopes) else { throw ComponentAdapterError.denied }
            } else {
                guard name == "list" || name == "read" && account.scopes.contains("drive.write")
                else { throw ComponentAdapterError.denied }
            }
        }
        for (role,file) in try HostFileSelection.grants(.object(fields)) {
            guard file.resource == resource, file.binding == binding.id, file.target == devices?.host,
                  (role == "source" && lease.directory && account.scopes.contains("drive.write") && file.actions.isSubset(of:["list","read"])) ||
                  (role == "output" && account.scopes.contains("drive.read") && file.actions == ["create"])
            else { throw ComponentAdapterError.denied }
        }
    }
}
