import Foundation

/// Strict public URL spelling for previews and all hops. Parsing a name is
/// not a network clearance. PublicWebHTTP verifies every DNS answer, pins
/// the chosen address and checks the connected peer on every request.
enum PublicWebURL {
    static let maximum = 4096
    static let searchHost = "api.mwmbl.org"

    private static func clean(_ raw: String) -> Bool {
        !raw.isEmpty && raw.utf8.count <= maximum && !raw.contains("\\") &&
            raw.range(of:#"%(?![0-9A-Fa-f]{2})"#,options:.regularExpression) == nil &&
            !raw.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0.properties.generalCategory == .control })
    }

    static func page(_ raw: String) throws -> URL {
        guard clean(raw), let schemeEnd = raw.range(of:"://"),
              raw[..<schemeEnd.lowerBound].lowercased() == "https" else {
            throw WebAccessError.invalidURL
        }
        let scheme = raw[..<schemeEnd.lowerBound].lowercased()
        let authority = raw[schemeEnd.upperBound...].prefix { !"/?#".contains($0) }
        guard !authority.isEmpty, !authority.contains("@"), !authority.contains("%"),
              !authority.hasSuffix(":"), !authority.contains(where:{ !$0.isASCII }),
              let parts = URLComponents(string:raw), parts.user == nil, parts.password == nil,
              let name = parts.host?.lowercased(),
              !name.isEmpty, !name.hasSuffix("."), !name.contains("%"),
              authority.lowercased() == name + (parts.port.map { ":\($0)" } ?? "") else {
            throw WebAccessError.invalidURL
        }
        guard (parts.port ?? 443) == 443,
              name != searchHost,
              !["localhost","local","localdomain","internal","intranet","lan","home","arpa",
                "corp","private","test","invalid","example","onion","alt"].contains(where: {
                    name == $0 || name.hasSuffix("." + $0)
                }) else { throw WebAccessError.denied }

        let path = parts.percentEncodedPath
        guard !path.hasPrefix("//") else { throw WebAccessError.invalidURL }
        let query = parts.percentEncodedQuery.map { "?" + $0 } ?? ""
        // Strip fragments. Rebuild from individually validated components
        // so the exact same ASCII authority reaches DNS, TLS and Host.
        let wire = scheme + "://" + name + path + query
        guard wire.utf8.count <= maximum, let url = URL(string:wire,encodingInvalidCharacters:false),
              url.absoluteString == wire, let decoded = wire.removingPercentEncoding,
              !decoded.utf8.contains(where: { $0 < 32 || $0 == 127 }), !decoded.contains("\\")
        else { throw WebAccessError.invalidURL }

        guard CloudBoundary.classify(decoded) == .ordinary else { throw WebAccessError.denied }
        for item in parts.queryItems ?? [] {
            let key = item.name.lowercased().filter { $0.isLetter || $0.isNumber }
            guard !["key","sig","signature","session","sessionid","auth","oauth","oauthcode",
                    "xsrf","csrf","authkey","xamzsignature","xamzcredential","xgoogsignature",
                    "xgoogcredential","ticket","code"].contains(key),
                  CloudBoundary.classify(item.value ?? "",field:item.name) == .ordinary else {
                throw WebAccessError.denied
            }
        }
        do { _ = try PublicWebHTTP.Hop(url) }
        catch { throw WebAccessError.denied }
        return url
    }

    static func redirect(_ location: String, from source: URL) throws -> URL {
        guard clean(location), !location.hasPrefix("///") else { throw WebAccessError.blocked }
        let destination: URL
        if location.hasPrefix("//") {
            guard let scheme = source.scheme else { throw WebAccessError.blocked }
            destination = try page(scheme + ":" + location)
        } else if URLComponents(string:location)?.scheme != nil {
            destination = try page(location)
        } else {
            guard let resolved = URL(string:location,relativeTo:source)?.absoluteURL else {
                throw WebAccessError.blocked
            }
            destination = try page(resolved.absoluteString)
        }
        guard let from = source.host(percentEncoded:true), let to = destination.host(percentEncoded:true),
              destination.scheme == "https" else { throw WebAccessError.blocked }
        // Canonical apex ↔ www moves are the only cross-host exception.
        // Never forward a query to a new host, or infer shared ownership
        // from an arbitrary suffix or two labels under a public suffix.
        if from != to {
            guard destination.scheme == "https", source.query == nil, destination.query == nil,
                  from == "www." + to || to == "www." + from else { throw WebAccessError.blocked }
        }
        return destination
    }
}
