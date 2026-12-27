import AidesCore
import Foundation

extension GitHubAppRepository {
    /// No stringified IDs or extra fields. The picker row is a *claim* until
    /// the server has reloaded the installation under this user's credential.
    static func selection(_ settings:CJ, for account:HostAccount) throws -> Self {
        let denied = ComponentAdapterError.denied
        guard let raw = settings["githubRepository"],
              let value = try? JSONDecoder().decode(Self.self,from:JSONEncoder().encode(raw)),
              try CJ.encoding(value) == raw, value.appID == GitHubAppOAuth.appID,
              String(value.userID) == account.subject, !value.scopes.isEmpty,
              value.scopes.isSubset(of:GitHubAppOAuth.scopes),
              settings["resources"] == .array([.string(value.fullName)]),
              settings["connection"] == .id(account.id) else { throw denied }
        for key in ["appID","userID","installationID","ownerID","repositoryID"] {
            _ = try GitHubOperation.id(raw[key])
        }
        _ = try GitHubOperation.repository(value.fullName)
        return value
    }

    func permits(_ operations:[String], for account:HostAccount) -> Bool {
        let allowed = scopes.intersection(account.scopes)
        return !operations.isEmpty && operations.allSatisfy { GitHubOperation(rawValue:$0)?.permits(allowed) == true }
    }
}

struct GitHubSelection: Sendable {
    let account: HostAccount
    let lease: UUID
    let generation: UUID
    let area: UUID
    let memberEpoch: UUID?
    let repository: GitHubAppRepository

    func check(in state:ServerState) throws {
        try state.requireMember(account.installation.uuidString, in: area)
        guard state.componentEpoch(account.installation.uuidString, in: area) == memberEpoch,
              try state.connectionLease(account.id) == lease,
              state.components.connections[account.id] == (try CJ.encoding(account)),
              state.installed?[account.installation.uuidString]?.generation == generation
        else { throw ComponentAdapterError.conflict }
        try account.validateOwner(in:state)
        try account.validateAuthorization(in:state)
    }
}

extension OperationGateway {
    func gitHubSelection(_ p:CJ, state:ServerState, device:UUID, service:AidesService) async throws -> GitHubSelection? {
        guard p["action"] == .string("bind"), let raw = p["binding"],
              raw["enabled"] != .bool(false), raw["kind"] == .string("connector"),
              let id = raw["connection"]?.uuid, let row = state.components.connections[id],
              row["generation"] != nil, row["origin"] == .string(GitHubAppOAuth.origin) else { return nil }
        let actor = try policy.page(device,in:state)
        let account = try HostAccount.decode(row)
        let installation = try raw.identifier("installation")
        let area = try raw.identifier("area")
        try state.requireMember(installation.uuidString, in: area)
        guard account.id == id, account.installation == installation, raw["entry"] == .string(account.entry),
              registry.workspace == service.host.directory, let package = state.installed?[installation.uuidString],
              let generation = package.generation, let appID = GitHubAppOAuth.appID
        else { throw ComponentAdapterError.denied }
        try package.requireClient(p)
        try registry.verifyContents(package)
        let target = try GitHubAppRepository.selection(raw,for:account)
        guard target.scopes.isSubset(of:account.scopes), target.permits(raw["operations"]?.strings ?? [],for:account) else { throw ComponentAdapterError.denied }
        let proof = try GitHubSelection(account: account, lease: state.connectionLease(id), generation: generation,
            area: area, memberEpoch: state.componentEpoch(installation.uuidString, in: area), repository: target)
        let revision = state.contextRevision
        let check: @Sendable () async throws -> Void = {
            try Task.checkCancellation()
            let live = await service.store.snapshot()
            guard try policy.page(device,in:live) == actor, live.contextRevision == revision,
                  GitHubAppOAuth.appID == appID
            else { throw ComponentAdapterError.conflict }
            try proof.check(in:live)
        }
        let coordinator = OAuthCoordinator.current
        let secret = try await coordinator.credential(account,host:service.host,store:service.store,check:check)
        let vault = HostAccountVault(host:service.host)
        let api = GitHubAppAPI(access:secret.access,transport:coordinator.transport) {
            try await check()
            guard !secret.expired, try vault.read(account).version == secret.version
            else { throw ComponentAdapterError.conflict }
        }
        do {
            try await api.verify(target,appID:appID,subject:account.subject,requiring:target.scopes)
        } catch GitHubAppAPI.Failure.permission { throw ComponentAdapterError.denied }
        try await api.check()
        return proof
    }
}

extension ServerState {
    func bindGitHub(_ raw:CJ, binding:ComponentBinding, row:CJ, proof:GitHubSelection?,
                    fields:inout [String:CJ]) throws {
        guard row["generation"] != nil, row["origin"] == .string(GitHubAppOAuth.origin) else {
            guard raw["githubRepository"] == nil else { throw ComponentAdapterError.denied }
            return
        }
        if !binding.enabled {
            // Disabling must work offline, but cannot choose a new target.
            if let prior = components.settings[binding.id], prior["connection"] == raw["connection"],
               prior["resources"] == raw["resources"] { fields["githubRepository"] = prior["githubRepository"] }
            return
        }
        guard let proof, proof.area == binding.area, proof.account.id == raw["connection"]?.uuid,
              proof.account.installation.uuidString == binding.component,
              proof.repository == (try GitHubAppRepository.selection(raw,for:proof.account)),
              proof.repository.permits(raw["operations"]?.strings ?? [],for:proof.account)
        else { throw ComponentAdapterError.denied }
        try proof.check(in:self)
        fields["githubRepository"] = try .encoding(proof.repository)
    }
}
