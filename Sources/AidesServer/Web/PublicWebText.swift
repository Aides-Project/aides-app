import CoreFoundation
import Foundation

/// Text extraction only. Never instantiate a browser, an attributed-string
/// importer or an XML parser. URLs, declarations and page code are inert.
enum PublicWebText {
    struct Article: Sendable {
        let title: String
        let text: String
    }

    private static let byteLimit = 2 * 1024 * 1024

    static func extract(_ data: Data, contentType: String) throws -> Article {
        try Task.checkCancellation()
        guard data.count <= byteLimit else { throw WebAccessError.tooLarge }
        let mime = contentType.prefix { $0 != ";" }.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let html = mime == "text/html" || mime == "application/xhtml+xml"
        guard html || mime == "text/plain" || mime == "text/markdown" else { throw WebAccessError.unsupported }
        let source = try decode(data, contentType: contentType, html: html)
        guard !source.utf8.contains(where: { $0 < 32 && !(9...13).contains($0) || $0 == 127 }),
              !source.hasPrefix("%PDF-") else { throw WebAccessError.unsupported }

        let article: Article
        if html {
            var scanner = Scanner(source, xhtml: mime == "application/xhtml+xml")
            article = try scanner.read()
            if isChallenge(article) { throw WebAccessError.blocked }
            if article.text.utf8.count < 96 && ["loading", "loading…", "loading...", "加载中…", "加载中..."]
                .contains(article.text.lowercased()) { throw WebAccessError.unavailable }
        } else {
            // Preserve Markdown indentation and literal angle brackets/entities.
            let body = source.replacingOccurrences(of: "\r\n", with: "\n", options: .literal)
                .replacingOccurrences(of: "\r", with: "\n", options: .literal)
            article = Article(title: "", text: body)
        }
        try Task.checkCancellation()
        guard article.text.unicodeScalars.contains(where: { !$0.properties.isWhitespace }) else {
            throw WebAccessError.unavailable
        }
        return article
    }

    static func plain(_ html: String) -> String {
        guard html.utf8.count <= byteLimit else { return "" }
        var scanner = Scanner(html, xhtml: false)
        guard let article = try? scanner.read() else { return "" }
        return article.text.replacingOccurrences(of: "\n", with: " ", options: .literal)
    }

    private static func isChallenge(_ article: Article) -> Bool {
        guard article.text.utf8.count < 4096 else { return false }
        let title = article.title.lowercased()
        let text = article.text.lowercased()
        return ["just a moment...", "just a moment…", "access denied", "attention required! | cloudflare",
                "verify you are human", "安全验证", "访问验证"].contains(title)
            || ["verify you are human", "please verify you are a human", "checking your browser",
                "enable javascript and cookies to continue", "please complete the security check",
                "请完成人机验证"].contains { text.hasPrefix($0) }
    }

    private static func decode(_ data: Data, contentType: String, html: Bool) throws -> String {
        if data.starts(with: [0xef, 0xbb, 0xbf]) {
            guard let result = String(data: data.dropFirst(3), encoding: .utf8) else { throw WebAccessError.unsupported }
            return result
        }
        if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) {
            guard data.count.isMultiple(of: 2), let result = String(data: data, encoding: .utf16) else {
                throw WebAccessError.unsupported
            }
            return result
        }
        var charset = contentType.lowercased().firstMatch(of: /;\s*charset\s*=\s*["']?([a-z0-9._-]+)/)
            .map { String($0.1) }
        if charset == nil && html {
            let start = String(decoding: data.prefix(2048), as: UTF8.self).lowercased()
            charset = start.firstMatch(of: /<meta\s[^>]*?\bcharset\s*=\s*["']?([a-z0-9._-]+)/)
                .map { String($0.1) }
        }
        let encoding: String.Encoding
        switch charset {
        case nil, "utf-8", "utf8", "us-ascii": encoding = .utf8
        case "utf-16le": encoding = .utf16LittleEndian
        case "utf-16be": encoding = .utf16BigEndian
        case "iso-8859-1", "windows-1252", "latin1": encoding = .windowsCP1252
        case "gbk", "gb2312", "gb18030", "big5":
            let name = charset == "big5" ? "Big5" : "GB18030"
            let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            guard cf != kCFStringEncodingInvalidId else { throw WebAccessError.unsupported }
            encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
        default: throw WebAccessError.unsupported
        }
        guard let result = String(data: data, encoding: encoding) else { throw WebAccessError.unsupported }
        return result
    }
}

private extension PublicWebText {
    typealias Bytes = ArraySlice<UInt8>

    /// Consume each token once. An ignored subtree tracks only its opening
    /// element and matching nested elements, never an unbounded DOM or stack.
    struct Scanner {
        private var bytes: Bytes
        private let xhtml: Bool
        private var title = ""
        private var body = Content()
        private var head = false
        private var ignored: String?
        private var depth = 0
        private static let raw: Set<String> = ["script", "style", "textarea", "iframe", "xmp", "title"]
        private static let omit: Set<String> = ["nav", "footer", "aside", "template", "noscript", "svg", "canvas",
                                                 "object", "button", "select", "dialog", "form"]
        private static let void: Set<String> = ["area", "base", "br", "col", "embed", "hr", "img", "input",
                                                 "link", "meta", "param", "source", "track", "wbr"]
        private static let blocks: Set<String> = ["address", "article", "blockquote", "br", "dd", "div", "dl",
            "dt", "figcaption", "figure", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "li", "main",
            "ol", "p", "pre", "section", "table", "tr", "ul"]

        init(_ source: String, xhtml: Bool) {
            bytes = Array(source.utf8)[...]
            self.xhtml = xhtml
        }

        mutating func read() throws -> Article {
            while !bytes.isEmpty {
                try Task.checkCancellation()
                let start = bytes.startIndex
                if bytes.starts(with: "<!--".utf8) {
                    bytes.removeFirst(4)
                    while let dash = bytes.firstIndex(of: 45), !bytes[dash...].starts(with: "-->".utf8) {
                        if dash & 0x3fff == 0 { try Task.checkCancellation() }
                        bytes = bytes[(dash + 1)...]
                    }
                    if let end = bytes.firstIndex(of: 45) { bytes = bytes[(end + 3)...] }
                    else { bytes = bytes.suffix(0) }
                } else if bytes.starts(with: "<!".utf8) || bytes.starts(with: "<?".utf8) {
                    let declaration = try tagContents()
                    // No internal DTD subsets or entity declarations.
                    guard !declaration.contains(91), !declaration.lowercasePrefix("!entity") else {
                        throw WebAccessError.unsupported
                    }
                } else if bytes.first == 60, let next = bytes.dropFirst().first, next == 47 || next.isLetterASCII {
                    let tag = Tag(try tagContents())
                    try consume(tag)
                } else {
                    // Literal '<' in comparisons is text, not the start of a tag.
                    let end = bytes.dropFirst().firstIndex(of: 60) ?? bytes.endIndex
                    if !head && ignored == nil { try body.append(bytes[start..<end]) }
                    bytes = bytes[end...]
                }
            }
            return Article(title: title.isEmpty ? body.heading : title, text: body.value)
        }

        /// A '>' inside a quoted attribute cannot end its tag.
        private mutating func tagContents() throws -> Bytes {
            bytes.removeFirst()
            let start = bytes.startIndex
            var quote: UInt8?
            for index in bytes.indices {
                if index & 0x3fff == 0 { try Task.checkCancellation() }
                let byte = bytes[index]
                if byte == quote { quote = nil }
                else if quote == nil {
                    if byte == 34 || byte == 39 { quote = byte }
                    else if byte == 62 {
                        let result = bytes[start..<index]
                        bytes = bytes[(index + 1)...]
                        return result
                    }
                }
            }
            throw WebAccessError.unavailable
        }

        private mutating func consume(_ tag: Tag) throws {
            let name = tag.name
            let closed = Self.void.contains(name) || (xhtml && tag.selfClosing)
            if !tag.end && Self.raw.contains(name) {
                if closed { return }
                // Do not tokenize '<' in raw script/style text, even while
                // skipping a different subtree. Only its own end tag counts.
                let closing = "</" + name
                var rest = bytes
                while let index = rest.firstIndex(of: 60) {
                    try Task.checkCancellation()
                    let suffix = rest[index...]
                    let end = index + closing.utf8.count
                    if suffix.lowercasePrefix(closing), end < bytes.endIndex,
                       bytes[end].isTagSpace || bytes[end] == 62 || bytes[end] == 47 {
                        if name == "title" && title.isEmpty && ignored == nil && !tag.hidden {
                            var text = Content()
                            try text.append(bytes[..<index])
                            title = String(text.value.unicodeScalars.prefix(256))
                        }
                        bytes = suffix
                        _ = try tagContents()
                        return
                    }
                    rest = suffix.dropFirst()
                }
                bytes = bytes.suffix(0)
                return
            }
            if let ignored {
                if name == ignored && !closed {
                    depth += tag.end ? -1 : 1
                    if depth == 0 { self.ignored = nil }
                }
                return
            }
            if !tag.end && (tag.hidden || Self.omit.contains(name)) {
                if !closed { ignored = name; depth = 1 }
                return
            }
            if name == "head" { head = !tag.end && !closed }
            if name == "body" { head = false }
            guard !head else { return }
            if name == "h1" { body.inHeading = !tag.end && body.heading.isEmpty }
            if name == "pre" { body.verbatim = !tag.end }
            if Self.blocks.contains(name) { body.separate("\n") }
            if name == "td" || name == "th" { body.separate(" ") }
        }
    }

    struct Tag {
        let name: String
        let end: Bool
        let selfClosing: Bool
        var hidden = false

        init(_ contents: Bytes) {
            var rest = contents
            end = rest.first == 47
            if end { rest.removeFirst() }
            selfClosing = rest.last == 47
            let token = rest.prefix { !$0.isTagSpace && $0 != 47 }
            name = String(decoding: token, as: UTF8.self).lowercased()
            rest.removeFirst(token.count)
            if end { return }
            while !rest.isEmpty {
                rest = rest.drop { $0.isTagSpace || $0 == 47 }
                let key = rest.prefix { !$0.isTagSpace && $0 != 61 && $0 != 47 }
                guard !key.isEmpty else { break }
                let attribute = String(decoding: key, as: UTF8.self).lowercased()
                if attribute == "hidden" || attribute == "inert" { hidden = true; return }
                rest = rest.dropFirst(key.count).drop { $0.isTagSpace }
                if rest.first != 61 { continue }
                rest = rest.dropFirst().drop { $0.isTagSpace }
                let value: Bytes
                if let quote = rest.first, quote == 34 || quote == 39 {
                    rest.removeFirst()
                    value = rest.prefix { $0 != quote }
                    rest = rest.dropFirst(value.count + 1)
                } else {
                    value = rest.prefix { !$0.isTagSpace }
                    rest.removeFirst(value.count)
                }
                if attribute == "class" {
                    let tokens = value.split(whereSeparator: \.isTagSpace)
                    hidden = tokens.contains { $0.elementsEqual("hidden".utf8) || $0.elementsEqual("d-none".utf8) }
                    if hidden { return }
                }
                if attribute == "role" || attribute == "aria-hidden" || attribute == "style" {
                    let text = String(decoding: value.filter { !$0.isTagSpace }, as: UTF8.self).lowercased()
                    switch attribute {
                    case "role": hidden = ["navigation", "contentinfo", "complementary"].contains(text)
                    case "aria-hidden": hidden = text == "true"
                    default: hidden = text.contains("display:none") || text.contains("visibility:hidden")
                    }
                    if hidden { return }
                }
            }
        }
    }
}

private extension UInt8 {
    var isTagSpace: Bool { self == 32 || (9...13).contains(self) }
    var isLetterASCII: Bool { (65...90).contains(self) || (97...122).contains(self) }
}

private extension ArraySlice where Element == UInt8 {
    func lowercasePrefix(_ name: String) -> Bool {
        starts(with: name.utf8, by: { byte, lower in
            (65...90).contains(byte) ? byte + 32 == lower : byte == lower
        })
    }
}

private extension PublicWebText {
    struct Content {
        var value = ""
        var heading = ""
        var inHeading = false
        var verbatim = false
        private var pending: Unicode.Scalar?
        private var headingCount = 0

        mutating func separate(_ separator: Unicode.Scalar) {
            if pending != "\n" { pending = separator }
        }

        mutating func append(_ bytes: Bytes) throws {
            var remaining = bytes
            while !remaining.isEmpty {
                try Task.checkCancellation()
                if remaining.first == 38, let end = remaining.prefix(24).firstIndex(of: 59),
                   let scalar = Self.entity(remaining[(remaining.startIndex + 1)..<end]) {
                    emit(scalar)
                    remaining = remaining[(end + 1)...]
                } else {
                    let end = remaining.dropFirst().firstIndex(of: 38) ?? remaining.endIndex
                    let text = String(decoding: remaining[..<end], as: UTF8.self)
                    for (i, scalar) in text.unicodeScalars.enumerated() {
                        if i & 0x3fff == 0 { try Task.checkCancellation() }
                        emit(scalar)
                    }
                    remaining = remaining[end...]
                }
            }
        }

        private mutating func emit(_ scalar: Unicode.Scalar) {
            if scalar.properties.isWhitespace && !verbatim { separate(" "); return }
            if scalar.properties.generalCategory == .control && !scalar.properties.isWhitespace { return }
            if scalar.properties.isBidiControl || scalar == "\u{feff}" || scalar == "\u{200b}" { return }
            if let pending, !value.isEmpty { value.unicodeScalars.append(pending) }
            if inHeading && headingCount < 256 {
                if pending != nil && !heading.isEmpty { heading += " " }
                heading.unicodeScalars.append(scalar)
                headingCount += 1
            }
            pending = nil
            value.unicodeScalars.append(scalar)
        }

        private static func entity(_ bytes: Bytes) -> Unicode.Scalar? {
            if bytes.first != 35 { return names[String(decoding: bytes, as: UTF8.self)] }
            var digits = bytes.dropFirst()
            let hex = digits.first == 120 || digits.first == 88
            if hex { digits.removeFirst() }
            guard let code = UInt32(String(decoding: digits, as: UTF8.self), radix: hex ? 16 : 10),
                  code > 0 else { return nil }
            return Unicode.Scalar(code)
        }

        // Unknown named references remain literal. Expansion is one pass and
        // happens exclusively inside text nodes, never back into markup.
        private static let names: [String: Unicode.Scalar] = [
            "amp": "&", "AMP": "&", "lt": "<", "LT": "<", "gt": ">", "GT": ">", "quot": "\"",
            "QUOT": "\"", "apos": "'", "nbsp": " ", "ensp": " ", "emsp": " ", "thinsp": " ",
            "ndash": "–", "mdash": "—", "hellip": "…", "bull": "•", "middot": "·", "lsquo": "‘",
            "rsquo": "’", "ldquo": "“", "rdquo": "”", "laquo": "«", "raquo": "»", "copy": "©",
            "reg": "®", "trade": "™", "pound": "£", "yen": "¥", "euro": "€", "cent": "¢",
            "deg": "°", "plusmn": "±", "times": "×", "divide": "÷", "le": "≤", "ge": "≥",
            "ne": "≠", "minus": "−", "rarr": "→", "larr": "←", "eacute": "é", "uuml": "ü"
        ]
    }
}
