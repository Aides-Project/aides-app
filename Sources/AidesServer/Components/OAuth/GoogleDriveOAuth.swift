import AidesCore
import Foundation

/// Only host-reviewed public desktop registrations are eligible. In particular,
/// Google's single-user setup is never an end-user configuration mechanism.
struct GoogleDriveReview: Sendable {
    let clientID: String
    let standardTier: Bool
    let verifiedDeletion: Bool
    let publicDistribution: Bool
    let driveAPI: Bool
    let regionalAccess: Bool
    let adminAccess: Bool
    var pickerEnabled = false

    func validate() throws {
        try validate(excluding:GoogleDriveAgentReview.installed?.clientID)
    }

    func validate(excluding other: String?) throws {
        // Google revocation can affect the entire project, including other clients.
        let others = [other,GmailOAuth.reviewedDesktopClient,GmailAgentReview.installed?.clientID].compactMap { $0 }
        guard clientID.wholeMatch(of:/[1-9][0-9]*-[a-z0-9]+\.apps\.googleusercontent\.com/) != nil,
              !others.contains(where:{ $0.prefix { $0 != "-" } == clientID.prefix { $0 != "-" } }),
              standardTier, verifiedDeletion, publicDistribution, driveAPI, regionalAccess, adminAccess
        else { throw ComponentAdapterError.unavailable }
    }
}

enum GoogleDriveOAuth {
    #if DEBUG
    @TaskLocal static var reviewed: GoogleDriveReview?
    #else
    static let reviewed: GoogleDriveReview? = nil
    #endif
    static let origin = GoogleDrivePurpose.view.origin
    static let scopes = GoogleDrivePurpose.view.scopes

    static func profile(_ review: GoogleDriveReview?) throws -> OAuthProvider {
        guard let review else { throw ComponentAdapterError.unavailable }
        return try adapter(.view,client:review.clientID) { try review.validate() }
    }

    /// A disabled review must stop new access, not prevent cleanup. Recreate
    /// only the original grant fingerprint from the host vault and the fixed
    /// Google endpoints. Never expose this adapter to discovery or execution.
    static func withdrawRetired(_ secret: HostAccountSecret, for account: HostAccount,
                                transport: ServiceTransport) async -> String {
        guard let purpose = GoogleDrivePurpose(rawValue:account.entry),
              let registration = secret.oauth, registration.verifiedSubject != nil,
              registration.client.wholeMatch(of:/[1-9][0-9]*-[a-z0-9]+\.apps\.googleusercontent\.com/) != nil,
              let provider = try? adapter(purpose,client:registration.client,check:{}),
              provider.accepts(secret,for:account) else { return "unconfirmed" }
        return await provider.withdraw(secret,for:account,transport:transport)
    }

    static func adapter(_ purpose: GoogleDrivePurpose, client: String,
                                    check: @escaping @Sendable () throws -> Void) throws -> OAuthProvider {
        try check()
        return try OAuthProvider(id:purpose.rawValue,origin:purpose.origin,declaration:purpose.rawValue,
            authorize:"https://accounts.google.com/o/oauth2/v2/auth",
            token:"https://oauth2.googleapis.com/token",revoke:"https://oauth2.googleapis.com/revoke",
            issuer:"https://accounts.google.com",client:.registered(client),scopes:purpose.scopes,rotating:false,
            parameters:["access_type":"offline","include_granted_scopes":"false","prompt":"select_account consent"],
            requested:{ selected in
                try check()
                guard purpose.permits(selected) else { throw ComponentAdapterError.denied }
                return Set(GoogleDrivePurpose.providerScopes)
            },granted:{ response,_ in
                let values = try response.field("scope").components(separatedBy:" ")
                guard values.count == Set(values).count else { throw ComponentAdapterError.denied }
                return Set(values)
            },verify:{ proof in
                try check()
                let info = try await GmailAgentOAuth.identity(proof.access,transport:proof.transport,beforeWrite:proof.check)
                try check()
                return try info.field("sub")
            })
    }
}
