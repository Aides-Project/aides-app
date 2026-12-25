import AidesCore
import Foundation

struct GoogleDriveAgentReview: Sendable {
    #if DEBUG
    @TaskLocal static var installed: Self?
    #else
    static let installed: Self? = nil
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

    func validate(now: Date = .now) throws {
        let registration = GoogleDriveReview(clientID:clientID,standardTier:standardTier,
            verifiedDeletion:verifiedDeletion,publicDistribution:publicDistribution,driveAPI:driveAPI,
            regionalAccess:regionalAccess,adminAccess:adminAccess)
        try registration.validate(excluding:GoogleDriveOAuth.reviewed?.clientID)
        let age = now.timeIntervalSince(firstObtained)
        guard mcpAPI, agentClient, age >= 0, age < 30 * 86_400,
              Set(pins.keys) == Self.tools, pins.values.allSatisfy({ $0.wholeMatch(of:/[a-f0-9]{64}/) != nil })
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
