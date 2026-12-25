import AidesCore
import Foundation

/// Every operation is bound to the account and catalog the user reviewed.
/// These values never contain a secret, a provider reply or an endpoint override.
struct ComponentAccountReview: Equatable {
    enum Status: String {
        case connected, expired, unavailable, paused, reauthorizationRequired, disconnected

        var message: String {
            switch self {
            case .connected: L10n.text("Credential available on the workspace host.")
            case .expired: ExternalServiceState.expired.message
            case .unavailable: ExternalServiceState.credentialUnavailable.message
            case .paused: ExternalServiceState.paused.message
            case .reauthorizationRequired: AccountConnectionStatus.reauthorizationRequired.managementLabel
            case .disconnected: ExternalServiceState.disconnected.message
            }
        }
    }

    enum Result: String, CaseIterable {
        case verified, rejected, failed, unavailable

        var message: String {
            switch self {
            case .verified: L10n.text("Connection test passed.")
            case .rejected: L10n.text("The service rejected this credential.")
            case .failed: L10n.text("Connection test failed. Check the service and the host’s network connection.")
            case .unavailable: L10n.text("Testing is unavailable for this service or credential.")
            }
        }
    }

    let account: ComponentJSON
    let workspace: UUID
    let revision: Int
    let status: Status
    let canRotate: Bool

    var legacyHTTP: Bool {
        account["method"] == nil && account["declaration"] == nil &&
            account["scopes"] == nil && account.text("origin").hasPrefix("https://")
    }

    var allowsReplacement: Bool {
        canRotate && ![.paused,.reauthorizationRequired,.disconnected].contains(status) &&
            (legacyHTTP || account.allowsCredentialReplacement) &&
            !ComponentOAuthService.required(entry: account.text("entry"), declaration: account.text("declaration"),
                                            origin: account.text("origin"))
    }

    static func validHTTPToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 8192 &&
            value.trimmingCharacters(in: .whitespacesAndNewlines) == value &&
            value.rangeOfCharacter(from: .controlCharacters) == nil && !value.contains(where: \.isNewline)
    }
}

extension ComponentClient {
    private func accountFields(_ account: ComponentJSON, workspace: UUID, at expected: Int) throws -> Payload {
        guard !busy, revision == expected, connections.contains(account),
              UUID(uuidString: account.fieldID) != nil,
              let id = catalog?["workspaceID"]?.stringValue, UUID(uuidString: id) == workspace else {
            throw ServerError.invalidResponse
        }
        return ["workspaceID": .string(id), "connection": .string(account.fieldID), "revision": .number(Double(expected))]
    }

    func accountReview(_ account: ComponentJSON, workspace: UUID, at expected: Int) async throws -> ComponentAccountReview {
        let fields = try accountFields(account, workspace: workspace, at: expected)
        let reply = try await request("accountStatus", fields)
        guard let status = ComponentAccountReview.Status(rawValue: reply.text("status")) else {
            throw ServerError.invalidResponse
        }
        guard revision == expected, connections.contains(account),
              catalog?["workspaceID"] == fields["workspaceID"] else { throw ServerError.invalidResponse }
        let expired = status == .reauthorizationRequired && credentialIssue(account.fieldID) == .expired
        return ComponentAccountReview(account: account, workspace: workspace, revision: expected,
                                      status: expired ? .expired : status,
                                      canRotate: status != .reauthorizationRequired && reply.flag("canRotate"))
    }

    func testCredential(_ review: ComponentAccountReview) async throws -> ComponentAccountReview.Result {
        guard review.allowsReplacement, review.status == .connected else { throw ServerError.invalidResponse }
        let fields = try accountFields(review.account, workspace: review.workspace, at: review.revision)
        let reply = try await request("probeAccount", fields)
        guard let outcome = ComponentAccountReview.Result(rawValue: reply.text("status")) else {
            throw ServerError.invalidResponse
        }
        return outcome
    }

    func replaceHTTPToken(_ token: String, review: ComponentAccountReview) async throws {
        guard review.legacyHTTP, review.allowsReplacement, ComponentAccountReview.validHTTPToken(token) else {
            throw ServerError.invalidResponse
        }
        var fields = try accountFields(review.account, workspace: review.workspace, at: review.revision)
        fields["secret"] = .string(token)
        let reply = try await change("rotateAccount", fields, at: review.revision)
        guard let replacement = UUID(uuidString: reply.text("connection")),
              replacement != UUID(uuidString: review.account.fieldID) else { throw ServerError.invalidResponse }
    }
}
