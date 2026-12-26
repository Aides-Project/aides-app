import Foundation

/// Only the host build can attest to the key's ownership and restrictions.
/// Public search shares the API project, never the user's OAuth grant.
struct YouTubeSearchApproval {
    struct Review: Sendable {
        enum Check: Hashable, Sendable {
            case soleProject, operatorCustody, dataAPIOnly, quotaAndAudit, privacyAndBranding
        }

        let environment: TrustedOAuth.Environment
        let reference: Int
        let oauthReference: Int
        let repositoryID: Int
        let projectNumber: String
        let keySHA256: String
        let checks: Set<Check>
        let expires: Date
    }

    // See scripts/ecosystem-google-oauth.md. Do not include API keys here.
    private static let production: Review? = nil
    #if DEBUG && !AIDES_RELEASE_BUILD
    private static let testing: Review? = nil
    #endif

    private let review: Review
    private let provider: OAuthProvider

    static func current() throws -> Self {
        guard let environment = TrustedOAuth.buildEnvironment else { throw ComponentAdapterError.unavailable }
        #if DEBUG && !AIDES_RELEASE_BUILD
        let row = environment == .testing ? testing : production
        #else
        let row = production
        #endif
        return try Self(row, environment: environment, providers: EcosystemOAuthReview.installed)
    }

    init(_ row: Review?, environment: TrustedOAuth.Environment, providers: [OAuthProvider], now: Date = .now) throws {
        let candidates = providers.filter { $0.id == "youtube" }
        guard let row, row.environment == environment, row.expires > now, row.reference > 0, row.oauthReference > 0,
              row.checks == [.soleProject, .operatorCustody, .dataAPIOnly, .quotaAndAudit, .privacyAndBranding],
              row.keySHA256.wholeMatch(of: /[a-f0-9]{64}/) != nil,
              candidates.count == 1, let provider = candidates.first,
              let client = provider.registeredClientID, client.prefix(while: { $0 != "-" }) == row.projectNumber,
              let review = provider.ecosystem, review.family == .google, review.component == "youtube",
              review.repositoryID == row.repositoryID, review.reviewID == "youtube.\(environment.rawValue).\(row.oauthReference)",
              review.permits(id: provider.id, origin: provider.origin, declaration: provider.declaration, scopes: provider.scopes)
        else { throw ComponentAdapterError.unavailable }
        self.review = row
        self.provider = provider
    }

    static func permits(_ package: InstalledComponent, installation: UUID) -> Bool {
        guard let approval = try? current(), let review = approval.provider.ecosystem else { return false }
        return review.trusts(approval.provider, package: package, installation: installation)
    }

    func requireKey(_ secret: String, now: Date = .now) throws {
        guard now < review.expires, !secret.isEmpty,
              ComponentAdapterHost.digest(Data(secret.utf8)) == review.keySHA256
        else { throw ComponentAdapterError.denied }
    }

    func apply(_ secret: String, method: String, url: URL, headers: inout [String:String]) throws {
        guard method == "GET", headers.isEmpty,
              url.absoluteString.hasPrefix(EcoN12b.origin + "/youtube/v3/search?"),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.map(\.name) == ["part", "type", "maxResults", "q", "fields"] +
                  (items.count == 6 ? ["pageToken"] : [])
        else { throw ComponentAdapterError.denied }
        try requireKey(secret)
        headers["X-Goog-Api-Key"] = secret
    }
}
