extension OAuthProvider {
    /// Add reviewed public client profiles here. Missing registration or
    /// ambiguous origin/declaration pairs must never start authorization.
    static let installed: [OAuthProvider] = [
        try? CloudflareOAuth.profile(CloudflareOAuth.reviewed), try? FastmailOAuth.profile()
    ].compactMap { $0 }
}
