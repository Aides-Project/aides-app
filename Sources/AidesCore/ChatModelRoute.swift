import Foundation

/// The billing route the user saw at confirmation. Rechecked in the same
/// transaction that changes a chat or accepts its next message.
public struct ChatModelRoute: Codable, Equatable, Sendable {
    public let modelID: UUID
    public let kind: ProviderKind
    public let model: String
    public let connectionID: UUID?
    public let method: CloudConnectionMethod?
    public let credentialRevision: Int?

    public init?(_ profile: ModelProfile, in state: AppState) {
        guard state.canUse(profile, interactively: true) else { return nil }
        let connection = state.cloudConnection(for: profile)
        modelID = profile.id
        kind = profile.kind
        model = profile.model
        connectionID = connection?.id
        method = connection?.method
        credentialRevision = connection?.credentialRevision
    }

    /// Rebuild the historical request for an amendment's content check.
    /// This does not assert that the route is currently available.
    package init(recordedModelID: UUID, kind: ProviderKind, model: String, connectionID: UUID?,
                 method: CloudConnectionMethod?, credentialRevision: Int?) {
        modelID = recordedModelID
        self.kind = kind
        self.model = model
        self.connectionID = connectionID
        self.method = method
        self.credentialRevision = credentialRevision
    }

    public func available(in state: AppState) -> Bool {
        guard let profile = state.models.first(where: { $0.id == modelID }) else { return false }
        return Self(profile, in: state) == self
    }
}
