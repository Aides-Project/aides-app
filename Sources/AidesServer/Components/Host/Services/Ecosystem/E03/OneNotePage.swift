import Foundation

/// Content is never rendered as HTML. Reject DTDs, active elements, character
/// encoding switches and ambiguous generated IDs before offering an edit.
struct OneNotePage: Sendable {
    struct Block: Sendable {
        let text: String
        let target: String?
    }
    let blocks: [Block]
    let mediaCount: Int
    let digest: String

    init(_ bytes: Data) throws {
        guard bytes.count <= 1 << 20, let raw = String(data:bytes,encoding:.utf8),
              !raw.utf8.contains(0) else { throw ComponentAdapterError.invalid }
        var html = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        if html.lowercased().hasPrefix("<!doctype html>") { html.removeFirst(15) }
        guard !html.contains("<!"), !html.contains("<?") else { throw ComponentAdapterError.invalid }
        let clean = html.replacingOccurrences(of:"&nbsp;",with:"&#160;")
        let parser = XMLParser(data:Data(clean.utf8))
        let delegate = OneNoteProjection()
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        guard parser.parse(), parser.parserError == nil, delegate.complete, delegate.stack.isEmpty,
              !delegate.invalid else { throw ComponentAdapterError.invalid }
        blocks = delegate.blocks
        mediaCount = delegate.mediaCount
        digest = ComponentAdapterHost.digest(bytes)
    }

    func replacing(_ ordinal: String, previous: String) throws -> String {
        guard let index = Int(ordinal), blocks.indices.contains(index), String(index) == ordinal,
              let target = blocks[index].target, blocks[index].text.utf8.elementsEqual(previous.utf8)
        else { throw ComponentAdapterError.conflict }
        return target
    }

    func verifies(_ returned: Self, ordinal: String?, text: String) -> Bool {
        guard mediaCount == returned.mediaCount else { return false }
        var expected = blocks.map(\.text)
        let actual = returned.blocks.map(\.text)
        if let ordinal {
            guard let index = Int(ordinal), expected.indices.contains(index) else { return false }
            expected[index] = text
            return actual == expected
        }
        // Graph appends to the first absolute-positioned div, not necessarily
        // the final block. Exactly one inserted paragraph must explain the result.
        guard actual.count == expected.count + 1 else { return false }
        let index = zip(actual,expected).prefix { $0 == $1 }.count
        return actual[index] == text && actual.dropFirst(index + 1).elementsEqual(expected.dropFirst(index))
    }
}

private final class OneNoteProjection: NSObject, XMLParserDelegate {
    var stack = [String]()
    var complete = false
    var invalid = false
    var blocks = [OneNotePage.Block]()
    var mediaCount = 0
    private var ids = Set<String>()
    private var current = ""
    private var target: String?
    private var blockDepth = 0
    private var suppressed = 0
    private var total = 0

    private func reject(_ parser: XMLParser) {
        invalid = true
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String:String]) {
        let tag = name.lowercased()
        guard stack.count < 48, stack.isEmpty ? tag == "html" : true,
              !attributes.keys.contains(where: { $0.lowercased().hasPrefix("on") }),
              !["script","iframe","form","svg","embed","input","button","base"].contains(tag)
        else { reject(parser); return }
        if let id = attributes["id"], !ids.insert(id).inserted { reject(parser); return }
        if tag == "body", complete || stack != ["html"] { reject(parser); return }
        stack.append(tag)
        guard stack.contains("body") else { return }
        if tag == "img" || tag == "object" { mediaCount += 1 }
        if suppressed > 0 { return }
        if ["style","object","img","audio","video","canvas","math","link","meta","template"].contains(tag) {
            target = nil
            suppressed = stack.count
            return
        }
        if blockDepth > 0 {
            if tag == "br" { current += "\n" }
            else { target = nil }
            return
        }
        if ["p","h1","h2","h3","h4","h5","h6","li","pre","blockquote"].contains(tag) {
            blockDepth = stack.count
            current = ""
            target = nil
            if tag == "p", stack.dropLast().allSatisfy({ ["html","body","div"].contains($0) }),
               Set(attributes.keys).isSubset(of:["id","lang","style","xml:lang"]),
               let id = attributes["id"], OneNoteWire.paragraph(id) { target = id }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard blockDepth != 0, suppressed == 0 else { return }
        total += string.utf8.count
        guard total <= 512 << 10 else { reject(parser); return }
        current += string
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard stack.last == name.lowercased() else { reject(parser); return }
        if stack.count == suppressed { suppressed = 0 }
        if stack.count == blockDepth {
            guard blocks.count < 4096 else { reject(parser); return }
            let text = current.replacingOccurrences(of:"\u{a0}",with:" ")
            if !text.isEmpty {
                guard OneNoteWire.safe(text,limit:512 << 10,lines:true) || text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
                else { reject(parser); return }
                blocks.append(.init(text:text,target:text.utf8.count <= 8192 ? target : nil))
            }
            blockDepth = 0
            target = nil
            current = ""
        }
        if stack.last == "body" { complete = true }
        stack.removeLast()
    }
}
