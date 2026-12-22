import AidesCore
import Foundation
import libxml2

struct ContentInline: Sendable {
    let mediaType: String
    let data: Data

    func validate() throws {
        guard ["image/png","image/jpeg"].contains(mediaType), !data.isEmpty else {
            throw ComponentAdapterError.invalid
        }
        guard data.count <= 256 << 10 else { throw ComponentAdapterError.limit }
    }
}

/// The protocol decoder must charge every part, including containers and
/// discarded alternatives, before allocating/decompressing its body.
struct ContentPartBudget {
    private var remaining = 16 << 20
    private var parts = 128

    mutating func consume(depth: Int, bytes: Int) throws {
        guard (0...16).contains(depth), parts > 0, (0...min(8 << 20,remaining)).contains(bytes) else {
            throw ComponentAdapterError.limit
        }
        remaining -= bytes
        parts -= 1
    }

    static func attachmentName(_ raw: String) throws -> String {
        let name = raw.precomposedStringWithCompatibilityMapping
        guard (try? ComponentFilePin.validate(name)) != nil, ComponentContentText.safe(name,multiline:false),
              !name.contains("%"), !name.hasSuffix("."), !name.hasPrefix("~"),
              name.unicodeScalars.allSatisfy({ !"/:\\".unicodeScalars.contains($0) }),
              !["app","pkg","exe","bat","command","sh","scpt","workflow","dmg","webloc","url","lnk",
                "js","jse","vbs","ps1","desktop","jar","com","scr","msi","html","htm","svg"]
                .contains((name as NSString).pathExtension.lowercased())
        else { throw ComponentAdapterError.invalid }
        return name
    }
}

/// Parse to inert blocks only. Never interpret serialized HTML, CSS, Markdown
/// or image URLs at the client. This parser has no resource-loader callback.
struct ContentProjection {
    enum Block {
        case text(String), item(String), link(ComponentDestination), image(ContentInline)
    }
    private(set) var blocks = [Block]()
    private(set) var blocked = false
    private var nodes = 0
    private var buffer = ""
    private var bullet = false
    private var images = 0
    private var imageBytes = 0
    private let inline: [String:ContentInline]

    init(body: Data, mediaType: String, original: String? = nil, inline: [String:ContentInline] = [:]) throws {
        guard body.count <= 256 << 10, inline.count <= 8 else { throw ComponentAdapterError.limit }
        guard let text = String(data:body,encoding:.utf8), ComponentContentText.safe(text) else {
            throw ComponentAdapterError.invalid
        }
        var bytes = 0
        for (key,value) in inline {
            guard (1...256).contains(key.utf8.count), key.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw ComponentAdapterError.invalid
            }
            try value.validate()
            bytes += value.data.count
        }
        guard bytes <= 512 << 10 else { throw ComponentAdapterError.limit }
        self.inline = inline
        if let original { try link(original) }
        switch mediaType {
        case "text/plain":
            // Keep whitespace and punctuation literal. Only stand-alone
            // destinations become separate, explicitly confirmed links.
            var start = text.startIndex
            for word in text.split(whereSeparator: { $0.isWhitespace }) {
                guard word.prefix(8).lowercased() == "https://", let target = ComponentDestination(String(word)) else { continue }
                buffer += text[start..<word.startIndex]
                try flush()
                try append(.link(target))
                start = word.endIndex
            }
            buffer += text[start...]
        case "text/html":
            if !text.isEmpty { try html(text) }
        default: throw ComponentAdapterError.invalid
        }
        try flush()
    }

    var plainText: String {
        blocks.compactMap { block in
            switch block {
            case .text(let value): value
            case .item(let value): "• " + value
            case .link, .image: nil
            }
        }.joined(separator:"\n")
    }

    private mutating func append(_ block: Block) throws {
        guard blocks.count < 512 else { throw ComponentAdapterError.limit }
        blocks.append(block)
    }

    private mutating func flush() throws {
        let value = buffer.trimmingCharacters(in:.whitespacesAndNewlines)
        if !value.isEmpty {
            guard ComponentContentText.safe(value) else { throw ComponentAdapterError.invalid }
            try append(bullet ? .item(value) : .text(value))
            bullet = false
        }
        buffer = ""
    }

    private mutating func link(_ raw: String) throws {
        guard let url = ComponentDestination(raw) else { blocked = true; return }
        try flush()
        try append(.link(url))
    }

    private mutating func image(_ raw: String) throws {
        guard images < 8 else { blocked = true; return }
        let image: ContentInline
        if raw.hasPrefix("cid:"), let value = inline[String(raw.dropFirst(4))] {
            image = value
        } else if let comma = raw.firstIndex(of:","),
                  ["data:image/png;base64","data:image/jpeg;base64"].contains(String(raw[..<comma])),
                  let data = Data(base64Encoded:String(raw[raw.index(after:comma)...])), !data.isEmpty {
            image = ContentInline(mediaType:raw.hasPrefix("data:image/png;") ? "image/png" : "image/jpeg", data:data)
        } else {
            blocked = true
            return
        }
        try image.validate()
        guard imageBytes + image.data.count <= 512 << 10 else { blocked = true; return }
        images += 1
        imageBytes += image.data.count
        try flush()
        try append(.image(image))
    }

    private mutating func html(_ text: String) throws {
        // No XML mode, DTDs or external entities. Pin the encoding instead of
        // honoring meta declarations. Bound work before allocating the tree.
        guard text.utf8.count(where: { $0 == 60 }) <= 8192,
              text.utf8.count(where: { $0 == 61 }) <= 8192 else { throw ComponentAdapterError.limit }
        let lower = text.lowercased().replacingOccurrences(of:"<!doctype html>",with:"")
        guard !lower.contains("<!doctype"), !lower.contains("<!entity"), !lower.contains("<?xml") else {
            throw ComponentAdapterError.invalid
        }
        let options = HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue |
            HTML_PARSE_IGNORE_ENC.rawValue | HTML_PARSE_NODEFDTD.rawValue
        guard let document = htmlReadMemory(text,Int32(text.utf8.count),nil,"UTF-8",Int32(options)) else {
            throw ComponentAdapterError.invalid
        }
        defer { xmlFreeDoc(document) }
        try visit(xmlDocGetRootElement(document),depth:0)
    }

    private static func attribute(_ node: xmlNodePtr, _ key: String) -> String? {
        guard let value = xmlHasProp(node,key)?.pointee.children, value.pointee.type == XML_TEXT_NODE,
              value.pointee.next == nil, let bytes = value.pointee.content else { return nil }
        return String(cString:bytes)
    }

    private mutating func visit(_ head: xmlNodePtr?, depth: Int) throws {
        var cursor = head
        while let node = cursor {
            cursor = node.pointee.next
            nodes += 1
            guard depth < 32, nodes <= 4096 else { throw ComponentAdapterError.limit }
            if node.pointee.type == XML_TEXT_NODE, let bytes = node.pointee.content {
                buffer += String(cString:bytes)
                continue
            }
            guard node.pointee.type == XML_ELEMENT_NODE else { continue }
            let tag = String(cString:node.pointee.name)
            switch tag {
            case "head", "script", "style", "link", "iframe", "frame", "object", "video", "audio",
                 "form", "button", "input", "textarea", "select", "template", "embed", "svg", "math",
                 "meta", "noscript", "canvas", "applet", "base":
                blocked = true
            case "img":
                try image(Self.attribute(node,"src") ?? "")
            case "a":
                try visit(node.pointee.children,depth:depth+1)
                if let address = Self.attribute(node,"href") { try link(address) }
            case "p","div","blockquote","hr","br","pre","li","ul","ol","tr","td","th","article","section",
                 "header","footer","h1","h2","h3","h4","h5","h6":
                try flush()
                if tag == "li" { bullet = true }
                try visit(node.pointee.children,depth:depth+1)
                try flush()
                if tag == "li" { bullet = false }
            default:
                // Unknown elements are transparent containers; never forward
                // attributes, handlers, element names or selector information.
                try visit(node.pointee.children,depth:depth+1)
            }
        }
    }
}
