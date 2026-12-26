import Foundation

/// A bounded, namespace-aware tree for DAV responses. Never consult a DTD,
/// resolve an entity, apply xml:base, or treat nested markup as scalar data.
final class DAVElement {
    let key: String
    fileprivate var text = ""
    fileprivate var children: [DAVElement] = []

    fileprivate init(_ name: String, _ namespace: String?) {
        switch namespace {
        case "DAV:": key = "d:" + name
        case "urn:ietf:params:xml:ns:caldav": key = "c:" + name
        case "urn:ietf:params:xml:ns:carddav": key = "a:" + name
        case "http://owncloud.org/ns": key = "oc:" + name
        default: key = "unknown"
        }
    }

    func elements(_ key: String) -> [DAVElement] { children.filter { $0.key == key } }

    func one(_ key: String) throws -> DAVElement {
        let matches = elements(key)
        guard matches.count == 1 else { throw ComponentAdapterError.invalid }
        return matches[0]
    }

    func scalar() throws -> String {
        guard children.isEmpty else { throw ComponentAdapterError.invalid }
        return text
    }

    func group() throws -> [DAVElement] {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ComponentAdapterError.invalid
        }
        return children
    }

    func status() throws -> Int {
        let value = try scalar().trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = value.wholeMatch(of: /HTTP\/[12](?:\.[01])? ([2-5][0-9]{2})(?: .*)?/),
              let code = Int(match.1) else { throw ComponentAdapterError.invalid }
        return code
    }

    static func parse(_ data: Data) throws -> DAVElement {
        guard data.count <= 2 << 20, !data.contains(0), let xml = String(data:data, encoding:.utf8),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY"),
              xml.firstMatch(of: /<\?xml[^?]*encoding\s*=\s*["'](?![Uu][Tt][Ff]-8["'])/) == nil
        else { throw ComponentAdapterError.invalid }
        let decoder = DAVTree()
        let parser = XMLParser(data:data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = decoder
        guard parser.parse(), parser.parserError == nil, decoder.stack.isEmpty, let root = decoder.root else {
            throw ComponentAdapterError.invalid
        }
        return root
    }
}

private final class DAVTree: NSObject, XMLParserDelegate {
    var root: DAVElement?
    var stack = [DAVElement]()
    private var nodes = 0

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String:String]) {
        guard nodes < 50_000, stack.count < 16, name.utf8.count <= 128,
              attributes["xml:base"] == nil, attributes["base"] == nil
        else { parser.abortParsing(); return }
        nodes += 1
        let node = DAVElement(name, namespaceURI)
        if let parent = stack.last { parent.children.append(node) }
        else if root == nil { root = node }
        else { parser.abortParsing(); return }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if stack.popLast() == nil { parser.abortParsing() }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let node = stack.last, node.text.utf8.count + string.utf8.count <= 512 << 10
        else { parser.abortParsing(); return }
        node.text += string
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        guard let value = String(data:data, encoding:.utf8) else { parser.abortParsing(); return }
        self.parser(parser, foundCharacters:value)
    }
}
