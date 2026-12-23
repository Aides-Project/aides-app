import AidesCore
import Foundation

/// The user grants one exact public URL. Neither the feed nor the model
/// supplies a follow-up request. Article links are for display by H4 only.
struct RSSSource: Sendable {
    let address: String
    let endpoint: ServiceEndpoint
    let url: URL

    init(_ raw: String) throws {
        guard raw.utf8.count <= 512, ComponentDestination(raw) != nil,
              var parts = URLComponents(string: raw, encodingInvalidCharacters: false),
              parts.scheme == "https", parts.fragment == nil,
              let decoded = raw.removingPercentEncoding, (try? ContentUse.screen(decoded)) != nil
        else { throw ComponentAdapterError.denied }
        // Permit public selectors used by RSS endpoints, never credentials,
        // arbitrary embedded URLs, routing instructions or tracking parameters.
        let allowed = ["feed", "format", "category", "tag", "id", "lang", "channel_id", "playlist_id", "type"]
        let query = parts.queryItems ?? []
        guard query.count <= 4, Set(query.map(\.name)).count == query.count,
              query.allSatisfy({ allowed.contains($0.name) &&
                  $0.value?.wholeMatch(of: /[a-zA-Z0-9_.-]{1,80}/) != nil }) else {
            throw ComponentAdapterError.denied
        }
        parts.query = nil
        guard let base = parts.string, let root = try? ServiceEndpoint(bound:base, privateNetwork:false),
              let target = try? root.validate(raw) else { throw ComponentAdapterError.denied }
        endpoint = root
        url = target
        address = raw
    }

    func link(_ raw: String) -> String {
        let absolute = raw.hasPrefix("/") && !raw.hasPrefix("//") ? "https://" + endpoint.authority + raw : raw
        guard let destination = ComponentDestination(absolute),
              var parts = URLComponents(url: destination.url, resolvingAgainstBaseURL:false) else { return "" }
        parts.host = destination.domain
        parts.scheme = "https"
        parts.port = nil
        parts.fragment = nil
        if parts.path.isEmpty { parts.path = "/" }
        if let query = parts.percentEncodedQueryItems {
            let kept = query.filter {
                let key = $0.name.removingPercentEncoding?.lowercased() ?? ""
                return !key.hasPrefix("utm_") && !["fbclid","gclid","mc_cid","mc_eid"].contains(key)
            }
            parts.percentEncodedQueryItems = kept.isEmpty ? nil : kept
        }
        guard let result = parts.string, ComponentDestination(result) != nil,
              let decoded = result.removingPercentEncoding, (try? ContentUse.screen(decoded)) != nil,
              decoded.range(of: #"(?i)[?&](?:[a-z_-]*(?:token|signature|secret|password|key)|sig|auth)="#,
                            options:.regularExpression) == nil else { return "" }
        return result
    }
}

struct RSSItem: Sendable {
    let id, version, title, date, link, text: String
    // Transient, never exposed to a package or committed as part of a snapshot.
    let content: Data
    let mediaType: String
}

struct RSSFeed: Sendable {
    static let limit = 1 << 20
    let items: [RSSItem]
    let partial: Bool

    init(_ data: Data, from source: RSSSource) throws {
        guard data.count <= Self.limit else { throw ComponentAdapterError.limit }
        guard !data.contains(0), let xml = String(data:data, encoding:.utf8),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY"),
              xml.firstMatch(of: /<\?xml[^?]*encoding\s*=\s*["'](?![Uu][Tt][Ff]-8["'])/) == nil
        else { throw ComponentAdapterError.invalid }
        let decoder = RSSDecoder()
        let parser = XMLParser(data:data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = decoder
        guard parser.parse(), parser.parserError == nil, decoder.complete else {
            throw decoder.failure ?? ComponentAdapterError.invalid
        }

        let dates = RSSDates()
        var ids = Set<String>(), links = Set<String>(), parsed = [RSSItem]()
        var dropped = false
        for entry in decoder.entries {
            try Task.checkCancellation()
            let identifier = entry["id"]?.value ?? ""
            let link = source.link(entry["link"]?.value ?? entry["permalink"]?.value ?? "")
            let field = entry["content"] ?? entry["summary"] ?? RSSField()
            let content = Data(field.value.utf8)
            let text = try ContentHost.plainText(body:content, mediaType:field.mediaType)
            let name = entry["title"] ?? RSSField()
            let label = try ContentHost.plainText(body:Data(name.value.utf8),mediaType:name.mediaType)
            // A title-only consumer (Widget or Agent search) is not a body
            // grant, even when a valid RSS item has only a description.
            let title = label.split(whereSeparator:\.isWhitespace).joined(separator:" ")
            guard !title.isEmpty || !link.isEmpty || !text.isEmpty else { dropped = true; continue }
            let stamp = entry["date"]?.value ?? entry["updated"]?.value ?? ""
            let date = dates.utc(stamp)
            let key = !identifier.isEmpty ? ["id",identifier] : !link.isEmpty ? ["link",link] : ["item",title,stamp,text]
            let id = try TaskBasis.fingerprint([source.address] + key)
            // A canonical link deduplicates entries even when the publisher
            // accidentally emits different GUIDs in this snapshot.
            let unique = ids.insert(id).inserted
            let newLink = link.isEmpty || links.insert(link).inserted
            guard unique && newLink else { continue }
            let version = try TaskBasis.fingerprint([id,title,date,link,field.mediaType,field.value])
            let display = title.isEmpty ? (link.isEmpty ? source.endpoint.host : link) : title
            parsed.append(.init(id:id, version:version, title:Self.clip(display,512),
                                date:date, link:link, text:text, content:content, mediaType:field.mediaType))
        }
        // Unknown times retain feed order. Do not supply the host's time zone.
        items = parsed.sorted { $0.date > $1.date }
        partial = dropped
    }

    static func clip(_ string: String, _ bytes: Int) -> String {
        guard string.utf8.count > bytes else { return string }
        var result = ""
        for scalar in string.unicodeScalars {
            guard result.utf8.count + scalar.utf8.count <= bytes else { break }
            result.unicodeScalars.append(scalar)
        }
        return result
    }
}

private struct RSSDates {
    let rfc822: [DateFormatter] = ["d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm Z"].map { pattern in
        let f = DateFormatter()
        f.locale = Locale(identifier:"en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT:0)
        f.dateFormat = pattern
        return f
    }

    func utc(_ raw: String) -> String {
        guard raw.utf8.count <= 80 else { return "" }
        if raw.wholeMatch(of:/\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:\d\d)/) != nil {
            return (try? Date(raw, strategy:Date.ISO8601FormatStyle(includingFractionalSeconds:raw.contains("."))))?.ISO8601Format() ?? ""
        }
        var text = raw
        if text.prefix(4).last == "," { text = String(text.dropFirst(4)).trimmingCharacters(in:.whitespaces) }
        guard text.wholeMatch(of:/\d{1,2} [a-zA-Z]{3} \d{4} \d\d:\d\d(?::\d\d)? (?:[+-]\d{4}|GMT|UTC|[ECMP][SD]T)/) != nil
        else { return "" }
        for f in rfc822 {
            if let date = f.date(from:text) { return date.ISO8601Format() }
        }
        return ""
    }
}

private struct RSSField {
    var value = ""
    var mediaType = "text/plain"
}

/// A strict streaming decoder. Only direct feed children in their declared
/// namespaces are fields. Foreign enclosures, Atom src and xml:base never
/// become retrieval instructions.
private final class RSSDecoder: NSObject, XMLParserDelegate {
    private let atom = "http://www.w3.org/2005/Atom"
    private var isAtom = false
    private var depth = 0, nodes = 0
    private var channel = false, channels = 0
    private var entry: [String:RSSField]?
    private var key: String?
    private var field = RSSField()
    private var fieldDepth: Int { isAtom ? 3 : 4 }
    private(set) var complete = false
    private(set) var failure: ComponentAdapterError?
    private(set) var entries = [[String:RSSField]]()

    private func reject(_ parser: XMLParser, _ issue: ComponentAdapterError = .invalid) {
        failure = issue
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI uri: String?,
                qualifiedName: String?, attributes: [String:String]) {
        depth += 1
        nodes += 1
        guard depth <= 32, nodes <= 16_384, attributes.count <= 64 else { reject(parser,.limit); return }
        let ns = uri ?? ""
        if depth == 1 {
            isAtom = ns == atom && name == "feed"
            if !isAtom && !(ns.isEmpty && name == "rss" && attributes["version"] == "2.0") { reject(parser) }
            return
        }
        if !isAtom && depth == 2 {
            channel = ns.isEmpty && name == "channel"
            if channel { channels += 1 }
            return
        }
        if depth == fieldDepth - 1, isAtom ? (ns == atom && name == "entry") : (channel && ns.isEmpty && name == "item") {
            guard entries.count < 256 else { reject(parser,.limit); return }
            entry = [:]
            return
        }
        guard entry != nil else { return }
        if depth > fieldDepth {
            guard key != nil else { return }
            guard field.mediaType == "text/html" else { reject(parser); return }
            // Rebuild inert structural tags, without arbitrary attributes.
            append("<\(name)>", parser)
            return
        }
        guard depth == fieldDepth else { return }
        field = RSSField()
        if isAtom && ns == atom {
            switch name {
            case "id", "updated": key = name
            case "published": key = "date"
            case "link":
                if (attributes["rel"] ?? "alternate") == "alternate", entry?["link"] == nil,
                   let href = attributes["href"] { entry?["link"] = RSSField(value:href) }
            case "content", "summary", "title":
                guard attributes["src"] == nil else { return }
                switch attributes["type"] ?? "text" {
                case "html", "xhtml", "text/html": field.mediaType = "text/html"
                case "text", "text/plain": break
                default: return
                }
                key = name
            default: break
            }
        } else if !isAtom {
            switch (ns,name) {
            case ("","title"), ("","link"): key = name
            case ("","guid"):
                key = "id"
                if attributes["isPermaLink"] != "false" { entry?["permalink"] = RSSField() }
            case ("","pubDate"), ("http://purl.org/dc/elements/1.1/","date"): key = "date"
            case ("","description"): key = "summary"; field.mediaType = "text/html"
            case ("http://purl.org/rss/1.0/modules/content/","encoded"): key = "content"; field.mediaType = "text/html"
            default: break
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard key != nil else { return }
        if depth > fieldDepth {
            append(string.replacingOccurrences(of:"&",with:"&amp;").replacingOccurrences(of:"<",with:"&lt;"), parser)
        } else { append(string, parser) }
    }

    private func append(_ string: String, _ parser: XMLParser) {
        let max = ["summary","content"].contains(key) ? 256 << 10 : 4096
        guard field.value.utf8.count + string.utf8.count <= max else { reject(parser,.limit); return }
        field.value += string
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        guard let value = String(data:data, encoding:.utf8) else { reject(parser); return }
        self.parser(parser, foundCharacters:value)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        defer { depth -= 1 }
        if depth > fieldDepth && key != nil { append("</\(name)>", parser) }
        if depth == fieldDepth, let key {
            field.value = field.value.trimmingCharacters(in:.whitespacesAndNewlines)
            if !field.value.isEmpty && entry?[key] == nil {
                entry?[key] = field
                if key == "id" && entry?["permalink"] != nil { entry?["permalink"] = field }
            }
            self.key = nil
        }
        if depth == fieldDepth - 1, let entry { entries.append(entry); self.entry = nil }
        if depth == 1 { complete = isAtom || channels == 1 }
    }
}
