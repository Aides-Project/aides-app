import AidesCore
import Foundation

extension OperationGateway {
    /// Called only by paired setup. Every subsequent network hop revalidates
    /// this same installation, revision, membership and account generation.
    func googleOfficeAccount(_ input: CJ, device: UUID, state: ServerState) throws -> (HostAccount,OAuthProvider) {
        let principal = try policy.page(device,in:state)
        guard input["workspaceID"]?.uuid == principal.workspace,
              let revision = input["revision"]?.intValue, state.contextRevision == revision,
              let area = input["area"]?.uuid, let id = input["connection"]?.uuid,
              let installation = input["installation"]?.uuid,
              let package = state.installed?[installation.uuidString],
              let row = state.components.connections[id] else { throw ComponentAdapterError.denied }
        try package.requireClient(input)
        try state.requireMember(installation.uuidString,in:area)
        try state.requireActiveConnection(id)
        let account = try HostAccount.decode(row)
        guard account.id == id, account.workspace == principal.workspace, account.installation == installation,
              account.scopes == ["file"], !account.expired, input["entry"] == .string(account.entry),
              GoogleOfficeFile(rawValue:account.entry) != nil,
              let provider = OAuthCoordinator.current.profile(origin:account.origin,declaration:account.entry),
              let review = provider.ecosystem, review.family == .google else { throw ComponentAdapterError.denied }
        try provider.requireCurrent(for:account,in:state)
        return (account,provider)
    }
}

extension HostAccount {
    func officeOperations(in state: ServerState, editable: Bool) -> Set<String> {
        let eligible = Set(catalogProjection(in:state)["serviceOperations"]?.strings ?? [])
        return Set(ServiceHost.adapters.flatMap { $0.routes }.compactMap { route -> String? in
            guard route.profile == entry, eligible.contains(route.operation),
                  route.action == "read" || route.action == "create" || editable else { return nil }
            return route.operation
        })
    }
}

extension ServerState {
    /// Apply this at saveBinding, shared by activation and advanced setup.
    /// A raw file ID, a different device, or a stale selection is insufficient.
    mutating func requireOfficeChoice(_ fields: [String:CJ], binding: ComponentBinding,
                                      product: GoogleOfficeFile, device: UUID) throws {
        try WorkspaceOffice.verifyOutput(.object(fields),binding:binding,target:devices?.host)
        if let key = try officeChoiceKey(fields,binding:binding,product:product,device:device,committing:true) {
            context.driveChoices[key] = nil
        }
    }

    /// Verify the same proof at activation preview without consuming it.
    func officeChoiceKey(_ fields: [String:CJ], binding: ComponentBinding, product: GoogleOfficeFile,
                         device: UUID, committing: Bool) throws -> String? {
        guard let id = fields["connection"]?.uuid, let row = components.connections[id],
              let operations = fields["operations"]?.strings, !operations.isEmpty,
              fields["operations"] == .array(operations.map(CJ.string)),
              fields["directoryID"] == nil, fields["slots"] == nil, fields["dataset"] == nil,
              fields["fileGrants"] == nil || !product.agent && committing, fields["apple"] == nil
        else { throw ComponentAdapterError.denied }
        try requireActiveConnection(id)
        let account = try HostAccount.decode(row)
        guard account.installation.uuidString == binding.component, account.id == id,
              account.entry == product.rawValue, account.scopes == ["file"],
              let provider = OAuthCoordinator.current.profile(origin:account.origin,declaration:account.entry),
              provider.ecosystem?.family == .google else { throw ComponentAdapterError.denied }
        try provider.requireCurrent(for:account,in:self)
        if fields["resources"] == nil || fields["resources"] == .array([]) {
            guard !product.agent, operations == ["create"],
                  account.officeOperations(in:self,editable:false).contains("create"),
                  ServiceHost.adapters.flatMap({ $0.routes }).contains(where:{
                      $0.profile == account.entry && $0.operation == "create" && $0.action == "create" && !$0.requiresResource
                  }) else { throw ComponentAdapterError.denied }
            return nil
        }
        guard let resource = fields["resources"]?.strings.first,
              fields["resources"] == .array([.string(resource)]), GoogleOfficeFile.valid(resource)
        else { throw ComponentAdapterError.denied }
        var requested = Set(operations)
        if !requested.isDisjoint(with:["list","export"]) {
            guard !product.agent, requested.isSuperset(of:["list","export"]),
                  let ops = installed?[binding.component]?.definition(binding)?["operations"]?.list,
                  ops.contains(where:WorkspaceOffice.isOutputList),
                  ops.contains(where:{ WorkspaceOffice.isExport($0,binding:binding) })
            else { throw ComponentAdapterError.denied }
            requested.remove("list")
        }
        let key = try GoogleDriveChoiceLease.key(in:self,account:account,device:device,area:binding.area,id:resource)
        guard let revision = contextRevision, revision < Int.max,
              let lease = context.driveChoices[key], lease.expires > .now,
              lease.connection == id, let editable = lease.officeEditable,
              lease.officeRevision == (committing ? revision : revision + 1),
              account.officeOperations(in:self,editable:editable).isSuperset(of:requested)
        else { throw ComponentAdapterError.denied }
        return key
    }
}
