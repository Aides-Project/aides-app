import AidesCore
import Foundation

struct PairingRequest: Decodable { let code: String; let name: String }
struct PairingResult: Encodable { let token: String; let deviceID: UUID }
struct InviteResult: Encodable { let code: String }
struct HealthResult: Encodable { let status = "ok" }
struct NewChat: Decodable {
    let title: String
    let role: ChatRole
    let projectID: UUID?
    let areaID: UUID?
    let id: UUID?
    var automaticallyTitle: Bool? = nil
}

struct NewProject: Decodable { let id: UUID?; let name: String; let areaID: UUID }
struct ProjectAreaChange: Decodable { let areaID: UUID }
struct NewMessage: Codable, Sendable {
    // Synthesized decoding keeps a missing value nil on legacy submissions.
    var inputPolicyVersion: Int? = AppState.currentInputPolicy
    let text: String
    let modelID: UUID?
    let approveCloud: Bool?
    let cloudPreferenceRevision: Int?
    let computerObservation: LegacyWorkspaceValue?
    let attachments: [ChatFileAttachment]?
    let toolkitResourceID: UUID?
    let toolkitMailAccountID: String?
    var selection: TurnSelection? = nil
    var operation: ProjectIntent? = nil
    var targetDevice: UUID? = nil
    var senderDescription: DeviceDescription? = nil
    var componentTimeZone: String? = nil
    var componentLocale: String? = nil
    var expectedRoute: ChatModelRoute? = nil
    var expectedApproval: UUID? = nil
    var sensitiveReply: SensitiveReplyConsent? = nil
    var agentToolProof: String? = nil
    var requestID: UUID? = nil
}
struct ChatModelSelection: Decodable {
    let modelID: UUID
    let expectedRoute: ChatModelRoute?
    let previousModelID: UUID?
}
struct ArchiveChat: Decodable { let report: String? }
struct SettingsChange: Decodable {
    let defaultModelID: UUID?
    let reviewModelID: UUID?
    let clearReviewModel: Bool?
    let preference: String?
    var expected: SettingsBaseline? = nil
}
struct NewModel: Decodable {
    let name: String
    let kind: ProviderKind
    let endpoint: String
    let model: String
    let apiKey: String?
}
