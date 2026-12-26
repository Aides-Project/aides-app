import AidesCore
import Foundation

/// The Google OAuth review is necessary but does not approve a tool. Install
/// only a host-reviewed descriptor digest, never live discovery data. The
/// deadline starts on first acquisition, not on build, login or refresh.
struct WorkspaceMCPReview: Sendable {
    let product: WorkspaceMCPProduct
    let clientID: String
    let reviewID: String
    let firstObtained: Date
    let pins: [String:String]
    let quota: GmailProjectQuota

    init(product: WorkspaceMCPProduct, clientID: String, reviewID: String,
         firstObtained: Date, pins: [String:String], daily: Int, perMinute: Int) {
        self.product = product
        self.clientID = clientID
        self.reviewID = reviewID
        self.firstObtained = firstObtained
        self.pins = pins
        // Count discovery as well as calls. Apply a conservative local limit
        // across all users, in addition to Google's project-wide throttling.
        self.quota = GmailProjectQuota(limit:daily,perMinute:min(perMinute,30))
    }

    // One immutable budget per dedicated Standard project, shared by accounts.
    // No approved agent projects or descriptor pins in the current build.
    private static let catalog: [Self] = []

    static func resolve(_ product: WorkspaceMCPProduct, tool: String) throws -> (Self, OAuthProvider) {
        let reviews = catalog.filter { $0.product == product }
        let providers = EcosystemOAuthReview.installed.filter { $0.id == product.agent }
        guard reviews.count == 1, let review = reviews.first, providers.count == 1,
              let provider = providers.first else { throw ComponentAdapterError.unavailable }
        try review.validate(provider,tool:tool)
        return (review,provider)
    }

    func validate(_ provider: OAuthProvider, tool: String, now: Date = .now) throws {
        let age = now.timeIntervalSince(firstObtained)
        let tools = product.tools
        guard provider.id == product.agent, provider.origin == product.origin,
              provider.declaration == product.agent, provider.registeredClientID == clientID,
              provider.ecosystem?.family == .google, provider.ecosystem?.reviewID == reviewID,
              age >= 0, age < 30 * 86_400, quota.limit > 0,
              pins[tool] != nil, Set(pins.values).count == pins.count,
              pins.allSatisfy({ name,pin in
                  tools[name]?.scopes.isSubset(of:provider.scopes) == true &&
                      pin.wholeMatch(of:/[0-9a-f]{64}/) != nil
              }) else { throw ComponentAdapterError.unavailable }
    }
}
