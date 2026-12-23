import Foundation

final class TableXML: NSObject, XMLParserDelegate {
    private var table = DataTable()
    private var depth = 0
    private var keys = [String](), values = [TableCell]()
    private var root = "", row = "", text = ""
    private var kind = TableCell.Kind.string
    private var typed: Bool?
    private var failure: (any Error)?

    func parse(_ source: String) throws -> DataTable {
        // Parse UTF-8 exclusively. Block *all* declarations, including local
        // DTDs and parameter entities, before libxml sees a byte.
        if let index = source.range(of: "<!")?.lowerBound {
            let prefix = source[..<index]
            throw TableIssue("declaration", prefix.count(where: \.isNewline) + 1, 1)
        }
        if source.hasPrefix("<?xml") {
            guard let end = source.range(of: "?>"), source[..<end.upperBound].utf8.count < 256,
                  source[..<end.upperBound].wholeMatch(of: /<\?xml\s+version\s*=\s*["']1\.0["'](?:\s+encoding\s*=\s*["'][uU][tT][fF]-8["'])?(?:\s+standalone\s*=\s*["'](?:yes|no)["'])?\s*\?>/) != nil
            else { throw TableIssue("encoding", 1, 1) }
        }
        let parser = XMLParser(data: Data(source.utf8))
        parser.delegate = self
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        let ok = parser.parse()
        if let failure { throw failure }
        guard ok, parser.parserError == nil, depth == 0 else {
            throw TableIssue("xml", parser.lineNumber, parser.columnNumber)
        }
        if typed == false { table.notices.append("xmlEnvelope") }
        return table
    }

    private func stop(_ parser: XMLParser, _ code: String) {
        if failure == nil { failure = TableIssue(code, parser.lineNumber, parser.columnNumber) }
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        stop(parser, "instruction")
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String] = [:]) {
        guard failure == nil else { return }
        depth += 1
        guard !elementName.contains(":"), elementName.utf8.count <= 128 else { return stop(parser, "field") }
        if depth == 3 {
            guard keys.count < 64 else { failure = FormatFailure.limit; return parser.abortParsing() }
            guard typed == nil || typed == !attributes.isEmpty else { return stop(parser, "attributes") }
            typed = !attributes.isEmpty
            text = ""
            if attributes.isEmpty {
                keys.append(elementName)
                kind = .string
            } else {
                guard root == "records", row == "record", elementName == "field", attributes.count == 2,
                      let name = attributes["name"], let type = attributes["type"],
                      let fieldKind = TableCell.Kind(rawValue: type) else { return stop(parser, "attributes") }
                keys.append(name)
                kind = fieldKind
            }
        } else {
            guard attributes.isEmpty else { return stop(parser, "attributes") }
            if depth == 1 { root = elementName }
            else if depth == 2, row.isEmpty || row == elementName { row = elementName }
            else { stop(parser, "nested") }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if depth == 3 {
            guard text.utf8.count + string.utf8.count <= 65536 else {
                failure = FormatFailure.limit
                return parser.abortParsing()
            }
            text += string
        } else if !string.allSatisfy({ $0.isWhitespace }) { stop(parser, "mixed") }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard failure == nil else { return }
        if depth == 3 {
            guard kind == .string || TableCell.token(text)?.kind == kind else { return stop(parser, "type") }
            values.append(TableCell(text, kind))
        } else if depth == 2 {
            do { try table.append(keys, values, line: parser.lineNumber) }
            catch { failure = error; parser.abortParsing() }
            keys.removeAll(keepingCapacity: true)
            values.removeAll(keepingCapacity: true)
        }
        depth -= 1
    }
}
