import Foundation

extension ServiceSession {
    /// Probe only the configured tenant's public REST index. Keep its existing
    /// peer pin and never send the application password to the discovery URL.
    func wordpressSite() async throws -> ServiceResponse {
        guard route.profile == "wordpress", case .bound = route.endpoint else {
            throw ComponentAdapterError.denied
        }
        let site = try endpoint()
        let url = try Self.wordpressSiteURL(for: principal(), at: site)
        try await check()
        let response = try await transport.send(site, url: url, method: "GET", limit: 128 << 10, timeout: 15,
                                                beforeWrite: { try await check() })
        try await check()
        return response
    }

    static func wordpressSiteURL(for account: HostAccount, at site: ServiceEndpoint) throws -> URL {
        guard account.entry == "wordpress", !account.expired else { throw ComponentAdapterError.denied }
        let bound = try ServiceEndpoint.selfHosted(account)
        guard bound.privateNetwork == site.privateNetwork, try bound.url() == site.url() else {
            throw ComponentAdapterError.denied
        }
        return try site.url(segments: ["wp-json"], query: [
            .init(name: "_fields", value: "home,url,timezone_string,gmt_offset,namespaces")
        ], trailingSlash: true)
    }
}
