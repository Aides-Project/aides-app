import AidesCore
import Foundation

struct GoogleDriveAgentReview: Sendable {
    #if DEBUG
    @TaskLocal static var installed: GoogleDriveAgentReview? =
        GoogleDriveAgentReview.approved(TrustedOAuth.registration(.googledriveagent))
    #else
    static let installed = approved(TrustedOAuth.registration(.googledriveagent))
    #endif
    static let tools: Set<String> = ["search_files","get_file_metadata","read_file_content"]
    let clientID: String
    let firstObtained: Date
    let pins: [String:String]
    let quota: GmailProjectQuota
    let standardTier: Bool
    let verifiedDeletion: Bool
    let publicDistribution: Bool
    let driveAPI: Bool
    let mcpAPI: Bool
    let agentClient: Bool
    let regionalAccess: Bool
    let adminAccess: Bool
    var pickerEnabled = false

    /// Build once per host, so all accounts, workspaces and devices share a
    /// single budget. Do not consult the human Drive or Gmail registrations
    /// during static initialization. Cross-project checks run in validate().
    static func approved(_ registration: TrustedOAuth.Registration?) -> Self? {
        guard let registration, registration.review.service == .googledriveagent,
              registration.valid(now:.now), let agent = registration.agent else { return nil }
        // The most restrictive of the three Drive tools is content retrieval
        // at 1,000 calls/min per user. Count every RPC, even failed requests.
        return Self(clientID:registration.clientID,firstObtained:agent.firstObtained,pins:agent.pins,
                    quota:GmailProjectQuota(limit:agent.dailyLimit,perMinute:1000),
                    standardTier:agent.standardTier,verifiedDeletion:agent.verifiedDeletion,publicDistribution:true,
                    driveAPI:true,mcpAPI:true,agentClient:true,regionalAccess:true,adminAccess:true,
                    pickerEnabled:registration.pickerEnabled)
    }

    /// Long-lived processes must re-check expiry even after a private read.
    static func available(now: Date = .now) -> Bool {
        guard let installed else { return false }
        return (try? installed.validate(now:now)) != nil
    }

    func validate(now: Date = .now) throws {
        let registration = GoogleDriveReview(clientID:clientID,standardTier:standardTier,
            verifiedDeletion:verifiedDeletion,publicDistribution:publicDistribution,driveAPI:driveAPI,
            regionalAccess:regionalAccess,adminAccess:adminAccess)
        try registration.validate(excluding:GoogleDriveOAuth.reviewed?.clientID)
        let age = now.timeIntervalSince(firstObtained)
        guard mcpAPI, agentClient, age >= 0, age < 30 * 86_400, quota.limit > 0,
              Set(pins.keys) == Self.tools, Set(pins.values).count == pins.count,
              pins.values.allSatisfy({ $0.wholeMatch(of:/[a-f0-9]{64}/) != nil })
        else { throw ComponentAdapterError.unavailable }
    }
}

enum GoogleDriveAgentOAuth {
    static let origin = GoogleDrivePurpose.agent.origin
    static let scopes = GoogleDrivePurpose.agent.scopes

    static func profile(_ review: GoogleDriveAgentReview?) throws -> OAuthProvider {
        guard let review else { throw ComponentAdapterError.unavailable }
        return try GoogleDriveOAuth.adapter(.agent,client:review.clientID) { try review.validate() }
    }
}
