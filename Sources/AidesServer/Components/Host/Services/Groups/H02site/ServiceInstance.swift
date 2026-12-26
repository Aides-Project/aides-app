import AidesCore
import Foundation

/// A host-confirmed HTTPS deployment. This checks *where* a link goes. The
/// adapter must still check the resource grant and the exact permitted action.
struct ServiceInstance: Sendable {
    let endpoint: ServiceEndpoint
    private let discoveryOrigin: ServiceEndpoint?

    init(bound: String, privateNetwork: Bool) throws {
        let site = try ServiceEndpoint(bound: bound, privateNetwork: privateNetwork)
        try Self.check(site)
        // The anonymous root probe and all authenticated requests must share
        // one private DNS pin, even when the deployment is below a reverse proxy.
        let origin = try ServiceEndpoint(bound: "https://" + site.authority, privateNetwork: privateNetwork)
        endpoint = try origin.sharingPeer(at: bound)
        discoveryOrigin = origin
    }

    /// Wrapping a running session preserves its peer and cannot expand the
    /// authorized path to include the root of the host.
    init(endpoint: ServiceEndpoint) throws {
        try Self.check(endpoint)
        self.endpoint = endpoint
        discoveryOrigin = nil
    }

    private static func check(_ site: ServiceEndpoint) throws {
        guard site.scheme == "https", !site.host.hasSuffix(".invalid"),
              site.privateNetwork || !site.host.hasSuffix(".local"),
              !ComponentServiceSource.reserves(try site.url().absoluteString),
              try site.url().path(percentEncoded: true).split(separator: "/").allSatisfy({
                  $0.wholeMatch(of: /[A-Za-z0-9._~-]{1,128}/) != nil
              }) else { throw ServiceTransportError.endpoint }
    }

    func requireBase(_ absolute: String) throws {
        let url = try endpoint.validate(absolute)
        guard url.query(percentEncoded: true) == nil,
              Self.directory(url) == Self.directory(try endpoint.url())
        else { throw ServiceTransportError.endpoint }
    }

    private static func directory(_ url: URL) -> String {
        let path = url.path(percentEncoded: true)
        return path.hasSuffix("/") ? path : path + "/"
    }

    func match(_ href: String, path: [String], trailingSlash: Bool = false) throws -> URL {
        let expected = try endpoint.url(segments: path, trailingSlash: trailingSlash)
        guard try resolve(href).path(percentEncoded: true) == expected.path(percentEncoded: true)
        else { throw ServiceTransportError.endpoint }
        return expected
    }

    /// Do not let Foundation resolve and silently normalize dot segments
    /// before ServiceEndpoint gets to check the original path.
    func resolve(_ href: String, relativeTo base: URL? = nil) throws -> URL {
        guard !href.contains("?") else { throw ServiceTransportError.endpoint }
        return try target(href, relativeTo: base)
    }

    func target(_ reference: String, relativeTo base: URL?) throws -> URL {
        guard !reference.isEmpty, reference.utf8.count <= 16_384, !reference.hasPrefix("//"),
              reference.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw ServiceTransportError.endpoint }
        let source = try base.map { try endpoint.validate($0.absoluteString) } ?? endpoint.url(trailingSlash: true)
        let authority = "https://" + endpoint.authority
        let path = source.path(percentEncoded: true)
        let absolute: String
        if reference.hasPrefix("https://") {
            absolute = reference
        } else if reference.hasPrefix("/") {
            absolute = authority + reference
        } else if reference.hasPrefix("?") {
            absolute = authority + path + reference
        } else {
            guard !reference.prefix(while: { $0 != "/" && $0 != "?" }).contains(":") else {
                throw ServiceTransportError.endpoint
            }
            let directory = path.lastIndex(of: "/").map { String(path[...$0]) } ?? "/"
            absolute = authority + directory + reference
        }
        let checked = try endpoint.validate(absolute)
        let encoded = checked.path(percentEncoded: true)
        let prefix = try endpoint.url().path(percentEncoded: true)
        guard let decoded = encoded.removingPercentEncoding,
              !decoded.unicodeScalars.contains(where: {
                  $0.properties.isBidiControl || $0.properties.isDefaultIgnorableCodePoint
              }),
              prefix.isEmpty || prefix == "/" || encoded == prefix ||
                  encoded.hasPrefix(prefix.hasSuffix("/") ? prefix : prefix + "/")
        else { throw ServiceTransportError.endpoint }
        // Canonicalize authority spelling only. Keep opaque query octets intact.
        let query = checked.query(percentEncoded: true).map { "?" + $0 } ?? ""
        return try endpoint.validate(authority + encoded + query)
    }

    enum DAV: String, Sendable { case caldav, carddav }

    func discoverDAV(_ kind: DAV, transport: ServiceTransport,
                     beforeWrite: @escaping @Sendable () async throws -> Void) async throws -> URL {
        guard let discoveryOrigin else { throw ServiceTransportError.endpoint }
        try Task.checkCancellation()
        try await beforeWrite()
        let response = try await transport.davLookup(discoveryOrigin, service: kind.rawValue,
                                                     beforeWrite: beforeWrite)
        try Task.checkCancellation()
        try await beforeWrite()
        return try davLocation(response)
    }

    /// RFC 6764 discovery is anonymous. Never send anything to a Location.
    /// Accept only a confirmation of Nextcloud's known DAV collection root.
    func davLocation(_ response: ServiceResponse) throws -> URL {
        guard [301, 302, 303, 307, 308].contains(response.status),
              let location = response.headers["location"],
              location.hasPrefix("/") || location.hasPrefix("https://") else {
            throw ServiceTransportError.redirect
        }
        let expected = try endpoint.url(segments: ["remote.php", "dav"], trailingSlash: true)
        guard let url = try? resolve(location), Self.directory(url) == Self.directory(expected) else {
            throw ServiceTransportError.redirect
        }
        return expected
    }
}
