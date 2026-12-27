import AidesCore
import Foundation
import Vapor

extension OperationGateway {
    /// Paired setup only. Neither a component nor a model may supply a user
    /// token, an installation ID on GitHub, a repository name or a target URL.
    func gitHubRepositories(_ input: CJ, device: UUID, service: AidesService) async throws -> CJ {
        try input.fields("action workspaceID revision installation entry area connection hostCapabilities", "githubRepositories")
        let store = service.store
        let state = await store.snapshot()
        let actor = try policy.page(device, in: state)
        guard input["action"] == .string("githubRepositories"), input["entry"] == .string(GitHubAppOAuth.entry),
              input["workspaceID"]?.uuid == actor.workspace, registry.workspace == service.host.directory,
              let revision = input["revision"]?.intValue, revision == state.contextRevision,
              let area = input["area"]?.uuid, let connection = input["connection"]?.uuid,
              let installation = input["installation"]?.uuid,
              let package = state.installed?[installation.uuidString], let generation = package.generation,
              let row = state.components.connections[connection]
        else { throw Abort(.conflict) }
        try state.requireMember(installation.uuidString, in: area)
        try package.requireClient(input)
        let lease = try state.connectionLease(connection)
        let memberEpoch = state.componentEpoch(installation.uuidString, in: area)
        let account = try HostAccount.decode(row)
        guard account.id == connection, account.installation == installation, !account.expired,
              GitHubAppOAuth.validSubject(account.subject) else { throw Abort(.forbidden) }
        try GitHubAppOAuth.validate(account, package: package)
        try account.validateOwner(in: state)
        try account.validateAuthorization(in: state)
        try registry.verifyContents(package)
        guard let appID = GitHubAppOAuth.appID else { return Self.githubChoicesFailure("unavailable") }
        let check: @Sendable () async throws -> Void = {
            try Task.checkCancellation()
            let current = await store.snapshot()
            guard current.contextRevision == revision, try policy.page(device, in: current) == actor,
                  current.installed?[installation.uuidString]?.generation == generation,
                  current.componentEpoch(installation.uuidString, in: area) == memberEpoch,
                  current.components.connections[connection] == row,
                  try current.connectionLease(connection) == lease, !account.expired,
                  GitHubAppOAuth.appID == appID else { throw ComponentAdapterError.conflict }
            try current.requireMember(installation.uuidString, in: area)
            try account.validateOwner(in: current)
            try account.validateAuthorization(in: current)
        }
        return try await AccountConnectionWork.shared.run(in: store, connection: connection) {
            let coordinator = OAuthCoordinator.current
            do {
                let secret = try await coordinator.credential(account, host: service.host, store: store, check: check)
                let vault = HostAccountVault(host: service.host)
                let api = GitHubAppAPI(access: secret.access, transport: coordinator.transport) {
                    try await check()
                    guard !secret.expired, try vault.read(account).version == secret.version
                    else { throw ComponentAdapterError.conflict }
                }
                let result = try await api.choices(appID: appID, subject: account.subject)
                let rows = try result.repositories.compactMap { row -> CJ? in
                    let scopes = row.scopes.intersection(account.scopes)
                    guard !scopes.isEmpty else { return nil }
                    let choice = GitHubAppRepository(userID: row.userID, appID: row.appID,
                        installationID: row.installationID, ownerID: row.ownerID, repositoryID: row.repositoryID,
                        owner: row.owner, repo: row.repo, scopes: scopes)
                    return try CJ.encoding(choice)
                }
                try await api.check()
                return .object(["status": .string("ok"), "login": .string(result.user.login),
                                "userID": .int(result.user.id), "repositories": .array(rows)])
            } catch {
                try await check()
                switch error {
                case ComponentAdapterError.denied: return Self.githubChoicesFailure("denied")
                case ComponentAdapterError.limit, ServiceTransportError.limit: return Self.githubChoicesFailure("limit")
                case ComponentAdapterError.conflict: return Self.githubChoicesFailure("conflict")
                case ComponentAdapterError.unavailable, ServiceTransportError.connection, ServiceTransportError.timeout:
                    return Self.githubChoicesFailure("unavailable")
                default: return Self.githubChoicesFailure("failed")
                }
            }
        }
    }

    private static func githubChoicesFailure(_ status: String) -> CJ {
        .object(["status": .string(status), "repositories": .array([])])
    }
}
