import AidesCore
import Foundation

extension RetiredOAuthGrant {
    /// The dedicated password lives only in this task after local withdrawal.
    /// Never read a replacement secret, retry the deletion or roll back local
    /// state if the site cannot confirm that its password is gone.
    func withdrawNextcloud(scope: RetirementScope, receipt: UUID, service: AidesService,
                           transport: ServiceTransport) async -> String {
        guard account.isNextcloud, let prior, prior.oauth == nil, prior.refresh == nil,
              let endpoint = account.endpoint else { return "unconfirmed" }
        do {
            let credential = try NextcloudCredential.decode(prior.access, subject:account.subject)
            let site = try ServiceInstance(bound:endpoint, privateNetwork:account.privateNetwork)
            let digest = try TaskBasis.fingerprint(scope)
            try await credential.revoke(in:site, transport:transport) {
                let state = await service.store.snapshot()
                try account.validateOwner(in:state)
                try account.validateAuthorization(in:state)
                guard try Policy().page(scope.device, in:state).workspace == scope.workspace,
                      state.components.connections[account.id] == nil,
                      let row = state.accountRetirements?[receipt],
                      let record = try? RetirementReceipt.decode(row, id:receipt), record.scopeDigest == digest,
                      record.results.contains(where:{ $0.connection == account.id && $0.provider == "unconfirmed" })
                else { throw ComponentAdapterError.denied }
                try credential.requireDedicated(in:state, vault:HostAccountVault(host:service.host), account:account)
            }
            return "accepted"
        } catch { return "unconfirmed" }
    }
}
