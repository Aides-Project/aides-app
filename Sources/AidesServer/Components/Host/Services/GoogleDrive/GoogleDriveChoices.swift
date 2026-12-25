import AidesCore
import Foundation
import Vapor

extension OperationGateway {
    /// This paired setup route is not available to a component or a model.
    /// Its sole projection is the subset already authorized by drive.file.
    func googleDriveAccount(_ input: CJ, device: UUID, state: ServerState) throws -> HostAccount {
        let principal = try policy.page(device,in:state)
        guard input["workspaceID"]?.uuid == principal.workspace,
              let revision = input["revision"]?.intValue, revision == state.contextRevision,
              let area = input["area"]?.uuid, let id = input["connection"]?.uuid,
              let installation = input["installation"]?.uuid,
              let package = state.installed?[installation.uuidString], package.installation == installation,
              package.generation != nil, let row = state.components.connections[id] else { throw Abort(.conflict) }
        try state.requireMember(installation.uuidString,in:area)
        try package.requireClient(input)
        try state.requireActiveConnection(id)
        let account = try HostAccount.decode(row)
        guard account.id == id, account.installation == installation else { throw Abort(.forbidden) }
        try account.validateOwner(in:state)
        try account.validateAuthorization(in:state)
        try GoogleDriveService.requireView(account)
        return account
    }

    func googleDriveChoices(_ input: CJ, device: UUID, service: AidesService) async throws -> CJ {
        try input.fields("action workspaceID revision installation area connection hostCapabilities offset selectedID","googleDriveChoices")
        guard input["action"] == .string("googleDriveChoices"), let offset = input["offset"]?.intValue,
              (0...10000).contains(offset) else { throw Abort(.badRequest) }
        let chosen = try input["selectedID"].map { _ in try input.field("selectedID") }
        if let chosen, offset != 0 || !GoogleDriveItem.valid(chosen) { throw Abort(.badRequest) }
        let store = service.store, state = await store.snapshot()
        let account = try googleDriveAccount(input,device:device,state:state)
        let lease = try state.connectionLease(account.id)
        let session = try GoogleDriveChoiceLease.session(in:state,account:account,device:device)
        guard let package = state.installed?[account.installation.uuidString] else { throw Abort(.conflict) }
        try registry.verifyContents(package)
        let recheck: @Sendable () async throws -> Void = {
            try Task.checkCancellation()
            let current = await store.snapshot()
            guard try googleDriveAccount(input,device:device,state:current) == account,
                  try current.connectionLease(account.id) == lease,
                  try GoogleDriveChoiceLease.session(in:current,account:account,device:device) == session,
                  current.installed?[account.installation.uuidString]?.generation == package.generation
            else { throw Abort(.conflict) }
        }
        return try await AccountConnectionWork.shared.run(in:store,connection:account.id) {
            let endpoint = try ServiceEndpoint(official:GoogleDriveOAuth.origin)
            let auth = OAuthCoordinator.current
            let catalog = GoogleDriveCatalog(scope:account.generation.uuidString) { path, query, limit in
                guard path == GoogleDriveCatalog.files ||
                    chosen.map({ path == GoogleDriveCatalog.files + [$0] }) == true else { throw Abort(.forbidden) }
                let secret = try await auth.credential(account,host:service.host,store:store,check:recheck)
                let url = try endpoint.url(segments:path,query:query)
                let result = try await auth.transport.send(endpoint,url:url,method:"GET",
                    headers:["Authorization":"Bearer " + secret.access],limit:limit,beforeWrite:recheck)
                try await recheck()
                return result
            }
            do {
                let listing: GoogleDriveListing
                if let chosen { listing = try await .init(items:[catalog.metadata(chosen)]) }
                else { listing = try await catalog.choices() }
                if let chosen {
                    try await store.update { current in
                        guard try googleDriveAccount(input,device:device,state:current) == account,
                              try current.connectionLease(account.id) == lease,
                              try GoogleDriveChoiceLease.session(in:current,account:account,device:device) == session,
                              current.installed?[account.installation.uuidString]?.generation == package.generation,
                              let area = input["area"]?.uuid else { throw Abort(.conflict) }
                        let key = try GoogleDriveChoiceLease.key(in:current,account:account,device:device,area:area,id:chosen)
                        let choice = GoogleDriveChoiceLease(connection:account.id,fingerprint:key,
                                                            directory:listing.items.first?.directory == true)
                        current.context.driveChoices = current.context.driveChoices.filter { $0.value.expires > .now }
                        guard current.context.driveChoices.count < 512 else { throw Abort(.tooManyRequests) }
                        current.context.driveChoices[choice.fingerprint] = choice
                    }
                }
                let result = try listing.page(offset)
                try await recheck()
                var fields: [String:CJ] = ["status":.string(result.status),"items":.array(result.items.map(\.choice))]
                fields["next"] = result.next.map(CJ.int)
                return .object(fields)
            } catch let refusal as DriveRefusal {
                try await recheck()
                return .object(["status":.string(refusal.status),"items":.array([])])
            }
        }
    }
}
