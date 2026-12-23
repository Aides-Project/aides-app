extension OAuthProvider {
    /// Add reviewed public client profiles here. Missing registration or
    /// ambiguous origin/declaration pairs must never start authorization.
    static let installed: [OAuthProvider] = [
        try? CloudflareOAuth.profile(CloudflareOAuth.reviewed), try? FastmailOAuth.profile(),
        try? GmailAgentOAuth.profile(GmailAgentReview.installed),
        try? OneDriveOAuth.profile(OneDriveOAuth.reviewed),
        try? OutlookOAuth.profile(OutlookOAuth.reviewed), GmailOAuth.installed
    ].compactMap { $0 }
}
