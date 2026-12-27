import AidesCore
import Foundation

extension ServerState {
    func dropboxChoiceScope(_ account: HostAccount, area: UUID, device: UUID) throws -> String {
        guard let generation = installed?[account.installation.uuidString]?.generation,
              let profile = oauthIdentity("dropbox") else { throw ComponentAdapterError.denied }
        return try TaskBasis.fingerprint([
            "dropbox",account.workspace.uuidString,account.installation.uuidString,generation.uuidString,
            area.uuidString,componentEpoch(account.installation.uuidString, in: area)?.uuidString ?? "",device.uuidString,
            account.id.uuidString,account.generation.uuidString,connectionLease(account.id).uuidString,
            GoogleDriveChoiceLease.session(in:self,account:account,device:device),String(describing:profile.epoch)
        ])
    }

    /// A binding edit retains a previously chosen root. A new account, new
    /// root, or re-enabling a disabled binding needs a fresh user selection.
    func dropboxChoiceKey(_ fields: CJ, binding: ComponentBinding, device: UUID) throws -> String? {
        guard binding.entry == "dropbox", binding.enabled else { return nil }
        guard !binding.eligible, let id = fields["connection"]?.uuid, let row = components.connections[id],
              let selector = fields["resources"]?.strings.first, fields["resources"] == .array([.string(selector)]),
              fields["directoryID"] == nil, fields["slots"] == nil, fields["dataset"] == nil
        else { throw ComponentAdapterError.denied }
        try requireActiveConnection(id)
        let account = try HostAccount.decode(row)
        guard account.id == id, account.entry == binding.entry, account.declaration == binding.entry,
              account.installation.uuidString == binding.component, account.origin == EcoN09.origin,
              account.method == "oauth", !account.expired, EcoN09.metadata.isSubset(of:account.scopes)
        else { throw ComponentAdapterError.denied }
        try account.validateOwner(in:self)
        try account.validateAuthorization(in:self)
        _ = try DropboxRoot(selector,subject:account.subject)
        if let prior = components.settings[binding.id], prior["connection"] == fields["connection"],
           prior["resources"] == fields["resources"], bindings?.contains(where:{ $0.id == binding.id && $0.enabled }) == true {
            return nil
        }
        let scope = try dropboxChoiceScope(account,area:binding.area,device:device)
        let key = try TaskBasis.fingerprint([scope,selector])
        guard let lease = context.driveChoices[key], lease.connection == id, lease.directory, lease.expires > .now
        else { throw ComponentAdapterError.denied }
        return key
    }

    mutating func requireDropboxChoice(_ fields: [String:CJ], binding: ComponentBinding, device: UUID) throws {
        guard binding.entry == "dropbox", binding.enabled else { return }
        if let key = try dropboxChoiceKey(.object(fields),binding:binding,device:device) {
            context.driveChoices[key] = nil
        }
        guard let id = fields["connection"]?.uuid, let row = components.connections[id],
              let resource = fields["resources"]?.strings.first else { throw ComponentAdapterError.denied }
        let account = try HostAccount.decode(row)
        let output = EcoN09.content.isSubset(of:account.scopes)
        let source = output && EcoN09.write.isSubset(of:account.scopes)
        for (role,file) in try HostFileSelection.grants(.object(fields)) {
            guard file.resource == resource, file.binding == binding.id, file.target == devices?.host,
                  (role == "source" && source && file.actions.isSubset(of:["list","read"])) ||
                  (role == "output" && output && file.actions == ["create"])
            else { throw ComponentAdapterError.denied }
        }
    }
}
