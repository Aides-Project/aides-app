import Foundation

/// Inspect the package declaration without opening documents or resolving
/// relationships. A ZIP, HTML error page or different Office format cannot
/// become a copy just by changing its filename or HTTP Content-Type.
private final class WorkspaceContentTypes: NSObject, XMLParserDelegate {
    let part, type: String
    var depth = 0
    var found = false

    init(_ office: WorkspaceOffice) {
        part = "/" + office.mainPart
        type = office.mime + ".main+xml"
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String:String]) {
        defer { depth += 1 }
        guard namespaceURI == "http://schemas.openxmlformats.org/package/2006/content-types",
              depth == 0 ? name == "Types" : depth == 1 && ["Default","Override"].contains(name),
              let content = attributes["ContentType"] ?? (depth == 0 ? "" : nil),
              !content.lowercased().contains("macroenabled"), !content.lowercased().contains("vbaproject")
        else { parser.abortParsing(); return }
        guard name == "Override", attributes["PartName"] == part else { return }
        guard content == type, !found else { parser.abortParsing(); return }
        found = true
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName: String?) {
        depth -= 1
    }
}

extension WorkspaceOffice {
    func verifyTypes(_ data: Data) throws {
        guard data.count <= 1 << 20, !data.contains(0),
              let text = String(data:data,encoding:.utf8),
              !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY"),
              text.firstMatch(of: /<\?xml[^?]*encoding\s*=\s*["'](?![Uu][Tt][Ff]-8["'])/) == nil
        else { throw ComponentAdapterError.invalid }
        let parser = XMLParser(data:data)
        let decoder = WorkspaceContentTypes(self)
        parser.delegate = decoder
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        guard parser.parse(), parser.parserError == nil, decoder.found, decoder.depth == 0
        else { throw ComponentAdapterError.invalid }
    }
}
