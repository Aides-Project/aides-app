import Foundation
import NIOCore
import os

enum ServiceTransportError: Error, Equatable {
    case endpoint, address, redirect, limit, pagination, request, response, timeout, connection
}

/// Constructed only by a trusted adapter from a fixed profile or the user's connection record.
/// Keep the original encoded request target for signed URLs and opaque service cursors.
struct ServiceEndpoint: Sendable {
    let scheme: String
    let host: String
    let port: Int
    let privateNetwork: Bool
    let authority: String
    private let base: URLComponents
    private let root: [String]
    // Only this exact Google report target may carry encoded slashes in a site ID.
    private var searchTarget: URL?
    private var privatePeer = OSAllocatedUnfairLock<SocketAddress?>(initialState: nil)

    /// Reuse this endpoint across a sequence of pages/requests. A private DNS
    /// name must resolve to one unambiguous peer throughout the operation.
    func select(_ addresses: [SocketAddress]) throws -> SocketAddress {
        try ServiceAddress.verify(addresses, privateNetwork: privateNetwork)
        guard let selected = addresses.first, addresses.allSatisfy({ $0.port == port })
        else { throw ServiceTransportError.address }
        if privateNetwork {
            try privatePeer.withLock { pin in
                guard addresses.allSatisfy({ $0 == selected }), pin == nil || pin == selected
                else { throw ServiceTransportError.address }
                pin = selected
            }
        }
        return selected
    }

    /// Narrow the root without losing the private peer pin shared by a
    /// multi-step authorization. Neither authority nor tenant may change.
    func sharingPeer(at url: String) throws -> ServiceEndpoint {
        _ = try validate(url)
        var child = try ServiceEndpoint(bound: url, privateNetwork: privateNetwork)
        guard child.authority == authority else { throw ServiceTransportError.endpoint }
        child.privatePeer = privatePeer
        return child
    }

    init(official: String) throws {
        try self.init(bound: official, privateNetwork: false)
    }

    init(bound: String, privateNetwork: Bool) throws {
        let parts = try Self.parse(bound)
        guard let scheme = parts.scheme, ["https", "imaps", "smtps", "smtp+starttls"].contains(scheme),
              parts.query == nil, let name = parts.host, !name.isEmpty,
              scheme == "https" || (parts.port != nil && ["", "/"].contains(parts.path)),
              (1...65535).contains(parts.port ?? 443)
        else { throw ServiceTransportError.endpoint }
        self.scheme = scheme
        port = parts.port ?? 443
        host = name.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        self.privateNetwork = privateNetwork
        authority = name.lowercased() + (parts.port.map { ":\($0)" } ?? "")
        if let literal = try? SocketAddress(ipAddress: host, port: port) {
            try ServiceAddress.verify([literal], privateNetwork: privateNetwork)
        } else {
            let labels = host.components(separatedBy: ".")
            guard labels.count > 1, host.utf8.count <= 253,
                  labels.last?.contains(where: \.isLetter) == true, !host.hasSuffix(".localhost"),
                  labels.allSatisfy({ label in
                      (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                      label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                  }) else { throw ServiceTransportError.endpoint }
        }
        root = try Self.path(parts)
        base = parts
    }

    func url(segments: [String] = [], query: [URLQueryItem] = [], trailingSlash: Bool = false) throws -> URL {
        var target = base
        for segment in segments {
            guard !segment.isEmpty, let encoded = segment.addingPercentEncoding(
                withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))
            ) else { throw ServiceTransportError.endpoint }
            if !target.percentEncodedPath.hasSuffix("/") { target.percentEncodedPath += "/" }
            target.percentEncodedPath += encoded
        }
        if trailingSlash, !target.percentEncodedPath.hasSuffix("/") { target.percentEncodedPath += "/" }
        if !query.isEmpty {
            target.queryItems = query
            target.percentEncodedQuery = target.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let string = target.string else { throw ServiceTransportError.endpoint }
        return try validate(string)
    }

    static func searchConsole(site: String) throws -> (ServiceEndpoint, URL) {
        var endpoint = try ServiceEndpoint(official: ReportRead.console)
        let target = try ReportRead.target(site)
        endpoint.searchTarget = target
        return (endpoint, target)
    }

    func validate(_ absolute: String) throws -> URL {
        if let searchTarget {
            guard absolute.utf8.elementsEqual(searchTarget.absoluteString.utf8) else { throw ServiceTransportError.endpoint }
            return searchTarget
        }
        let parts = try Self.parse(absolute)
        guard scheme == "https", parts.scheme == scheme, parts.host?.lowercased() == base.host?.lowercased(),
              (parts.port ?? 443) == port, try Self.path(parts).starts(with: root, by: { $0.utf8.elementsEqual($1.utf8) }),
              let url = parts.url else { throw ServiceTransportError.endpoint }
        return url
    }

    private static func parse(_ string: String) throws -> URLComponents {
        guard string.utf8.count <= 16_384, !string.contains("\\"), !string.contains("#"),
              let parts = URLComponents(string: string, encodingInvalidCharacters: false),
              let scheme = parts.scheme, let name = parts.host, name.utf8.allSatisfy({ $0 < 128 }),
              parts.user == nil, parts.password == nil, !name.contains("%"),
              let prefix = string.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false).last,
              prefix.prefix(while: { $0 != "/" && $0 != "?" }) == name + (parts.port.map { ":\($0)" } ?? ""),
              string.hasPrefix(scheme + "://") else { throw ServiceTransportError.endpoint }
        return parts
    }

    private static func path(_ parts: URLComponents) throws -> [String] {
        let raw = parts.percentEncodedPath
        guard !raw.contains("//") else { throw ServiceTransportError.endpoint }
        return try raw.split(separator: "/").map { encoded in
            guard let text = encoded.removingPercentEncoding, text != ".", text != "..",
                  text.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\;").union(.controlCharacters)) == nil,
                  text.range(of: "%[0-9a-fA-F]{2}", options: .regularExpression) == nil
            else { throw ServiceTransportError.endpoint }
            return text
        }
    }
}

struct ServicePagination {
    private let initial: URL
    private let maxPages: Int
    private var seen: Set<String>

    init(initial: URL, maxPages: Int = 20) {
        self.initial = initial
        self.maxPages = min(maxPages, 100)
        self.seen = [initial.absoluteString]
    }

    mutating func next(_ link: String, on endpoint: ServiceEndpoint) throws -> URL {
        let first = try endpoint.validate(initial.absoluteString)
        let url = try endpoint.validate(link)
        guard first.path(percentEncoded: true) == url.path(percentEncoded: true) else {
            throw ServiceTransportError.pagination
        }
        try advance(cursor: link)
        return url
    }

    mutating func advance(cursor: String) throws {
        guard !cursor.isEmpty, cursor.utf8.count <= 16_384, seen.count < maxPages, seen.insert(cursor).inserted
        else { throw ServiceTransportError.pagination }
    }
}
