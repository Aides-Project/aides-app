import Foundation

struct ServiceDAVItem: Sendable {
    let url: URL
    let status: Int?
    let properties: [String: String]
    let failures: [String: Int]
}

extension ServiceResponse {
    /// Do not infer success from 207. A single property may have failed on an
    /// otherwise successful item. The caller also checks depth and selection.
    func multistatus(on endpoint: ServiceEndpoint) throws -> [ServiceDAVItem] {
        guard status == 207, body.count <= 2_097_152, !body.contains(0),
              let text = String(data: body, encoding: .utf8),
              !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY"),
              text.firstMatch(of: /<\?xml[^?]*encoding\s*=\s*["'](?![Uu][Tt][Ff]-8["'])/) == nil
        else { throw ComponentAdapterError.invalid }
        let decoder = DAVDecoder(endpoint)
        let parser = XMLParser(data: body)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = decoder
        guard parser.parse(), parser.parserError == nil, decoder.complete else {
            throw ComponentAdapterError.invalid
        }
        return decoder.items
    }
}

private final class DAVDecoder: NSObject, XMLParserDelegate {
    private let endpoint: ServiceEndpoint
    private var path: [String] = []
    private var text = ""
    private var seen: Set<String> = []
    private var url: URL?
    private var status: Int?
    private var properties: [String: String] = [:]
    private var failures: [String: Int] = [:]
    private var propStatus: Int?
    private var group: [String: String] = [:]
    private var resourceType = ""
    private var hasGroup = false
    private var hasProperties = false
    private(set) var items: [ServiceDAVItem] = []
    private(set) var complete = false

    init(_ endpoint: ServiceEndpoint) { self.endpoint = endpoint }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        guard !complete, path.count < 16 else { parser.abortParsing(); return }
        let element = namespaceURI == "DAV:" ? name : ""
        if path.isEmpty && element != "multistatus" { parser.abortParsing(); return }
        if path == ["multistatus", "response", "propstat"], element == "prop" {
            guard !hasProperties else { parser.abortParsing(); return }
            hasProperties = true
        }
        // Never concatenate text across markup in a scalar property or href.
        if path.last == "href" || path.last == "status" ||
            (path.count == 5 && path[3] == "prop" && !["", "resourcetype"].contains(path[4])) {
            parser.abortParsing()
            return
        }
        // Only an empty type (ordinary file) or a single DAV:collection
        // identifies a resource we can traverse. Keep other rows visible as
        // partial, without granting access to redirects or extension types.
        if path.count >= 5, path[3] == "prop", path[4] == "resourcetype" {
            resourceType = path.count == 5 && element == "collection" && resourceType.isEmpty
                ? "collection" : "unsupported"
        }
        path.append(element)
        text = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard text.utf8.count + string.utf8.count <= 16_384 else { parser.abortParsing(); return }
        if path.count >= 5, path[3] == "prop", path[4] == "resourcetype",
           !string.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            resourceType = "unsupported"
        }
        text += string
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        guard let string = String(data: data, encoding: .utf8) else { parser.abortParsing(); return }
        self.parser(parser, foundCharacters: string)
    }

    private func code() -> Int? {
        guard let match = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .wholeMatch(of: /HTTP\/[12](?:\.[01])? ([2-5][0-9]{2})(?: .*)?/) else { return nil }
        return Int(match.1)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        defer { path.removeLast(); text = "" }
        switch path {
        case ["multistatus", "response", "href"]:
            // Preserve raw percent escapes until the endpoint has checked them.
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let raw = value.hasPrefix("/") ? "https://" + endpoint.authority + value : value
            guard url == nil, !value.hasPrefix("//"), !value.contains("?"),
                  let target = try? endpoint.validate(raw),
                  seen.insert(target.path(percentEncoded: false)).inserted else { parser.abortParsing(); return }
            url = target
        case ["multistatus", "response", "status"]:
            guard status == nil, let code = code() else { parser.abortParsing(); return }
            status = code
        case ["multistatus", "response", "propstat", "status"]:
            guard propStatus == nil, let code = code() else { parser.abortParsing(); return }
            propStatus = code
        case ["multistatus", "response", "propstat"]:
            guard let code = propStatus, hasProperties else { parser.abortParsing(); return }
            for (name, value) in group {
                guard properties[name] == nil, failures[name] == nil else { parser.abortParsing(); return }
                if (200..<300).contains(code) { properties[name] = value }
                else { failures[name] = code }
            }
            propStatus = nil
            hasGroup = true
            hasProperties = false
            group.removeAll()
        case ["multistatus", "response"]:
            guard let target = url, (status != nil) != hasGroup, items.count < 4096 else {
                parser.abortParsing()
                return
            }
            items.append(.init(url: target, status: status, properties: properties, failures: failures))
            url = nil
            status = nil
            hasGroup = false
            properties.removeAll()
            failures.removeAll()
        case ["multistatus"]: complete = true
        default:
            if path.count == 5, path.prefix(4).elementsEqual(["multistatus", "response", "propstat", "prop"]),
               ["displayname", "resourcetype", "getcontentlength", "getcontenttype", "getlastmodified", "getetag"].contains(path[4]) {
                guard group[path[4]] == nil else { parser.abortParsing(); return }
                group[path[4]] = path[4] == "resourcetype" ? resourceType : text
                if path[4] == "resourcetype" { resourceType = "" }
            }
        }
    }
}
