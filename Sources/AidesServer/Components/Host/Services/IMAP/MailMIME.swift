import AidesCore
import Foundation

/// Deliberately limited RFC 5322/2045 reader. Only explicitly selected
/// text parts go to H4. Never descend into attached messages or archives.
struct MailHeaders {
    private var values = [String:String]()

    init(_ bytes: Data) throws {
        guard bytes.count <= 65536, let text = String(data:bytes, encoding:.utf8) else {
            throw ComponentAdapterError.invalid
        }
        var key = ""
        let retained = ["subject","from","to","cc","bcc","reply-to","content-type",
                        "content-transfer-encoding","content-disposition"]
        for line in text.components(separatedBy:"\r\n") {
            if line.isEmpty { break }
            guard line.utf8.count <= 8192, !line.contains(where:\.isNewline) else { throw ComponentAdapterError.invalid }
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                guard !key.isEmpty else { throw ComponentAdapterError.invalid }
                if values[key] != nil { values[key]?.append(" " + line.trimmingCharacters(in:.whitespaces)) }
            } else {
                guard let colon = line.firstIndex(of:":"), colon != line.startIndex else { throw ComponentAdapterError.invalid }
                key = line[..<colon].lowercased()
                guard key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw ComponentAdapterError.invalid }
                if retained.contains(key) {
                    guard values[key] == nil else { throw ComponentAdapterError.invalid }
                    values[key] = line[line.index(after:colon)...].trimmingCharacters(in:.whitespaces)
                }
            }
        }
    }

    subscript(_ key:String) -> String { values[key] ?? "" }

    static func quoted(_ bytes:Data) throws -> Data {
        var current = bytes.startIndex, result = Data()
        while current < bytes.endIndex {
            if bytes[current] != 61 {
                result.append(bytes[current])
            } else {
                guard current + 2 < bytes.endIndex else { throw ComponentAdapterError.invalid }
                let pair = bytes[(current+1)...(current+2)]
                if !pair.elementsEqual([13,10]) {
                    guard let byte = UInt8(String(decoding:pair,as:UTF8.self),radix:16) else {
                        throw ComponentAdapterError.invalid
                    }
                    result.append(byte)
                }
                current += 2
            }
            current += 1
        }
        return result
    }

    static func decoded(_ value:String) -> String {
        let pattern = /=\?([Uu][Tt][Ff]-8|[Uu][Ss]-[Aa][Ss][Cc][Ii][Ii])\?([bBqQ])\?([^? ]{1,998})\?=/
        var start = value.startIndex, result = "", previous = false
        for match in value.matches(of:pattern) {
            let before = value[start..<match.range.lowerBound]
            if !previous || !before.allSatisfy(\.isWhitespace) { result += before }
            let encoded = String(match.3)
            let data = match.2.lowercased() == "b" ? Data(base64Encoded:encoded)
                : try? quoted(Data(encoded.replacingOccurrences(of:"_",with:" ").utf8))
            result += data.flatMap { String(data:$0,encoding:.utf8) } ?? String(match.0)
            start = match.range.upperBound
            previous = true
        }
        return result + value[start...]
    }

    func addresses(_ key:String) throws -> [String] {
        guard !self[key].isEmpty else { return [] }
        return try self[key].components(separatedBy:",").map { part in
            let value = part.trimmingCharacters(in:.whitespaces)
            if let match = value.wholeMatch(of:/[^<>@]*<([^<>]+)>/) {
                return try MailCompose.address(String(match.1))
            }
            return try MailCompose.address(value)
        }
    }
}

struct MailMIME {
    struct File {
        let name:String
        let bytes:Data
    }

    let headers: MailHeaders
    private(set) var files = [File]()
    private var text: Data?
    private var html: Data?
    private var budget = ContentPartBudget()

    func body() throws -> (Data,String) {
        if let text { return (text,"text/plain") }
        if let html { return (html,"text/html") }
        throw ComponentAdapterError.unavailable
    }

    init(_ mime: Data, attachments:Bool = false) throws {
        guard mime.count <= 12 << 20 else { throw ComponentAdapterError.limit }
        let (head,payload) = try Self.split(mime)
        headers = head
        try parse(head,payload,depth:0,attachments:attachments,body:true)
    }

    private static func split(_ raw:Data) throws -> (MailHeaders,Data) {
        guard let end = raw.prefix(65540).range(of:Data("\r\n\r\n".utf8)) else {
            throw ComponentAdapterError.invalid
        }
        return try (MailHeaders(raw[..<end.lowerBound]),raw[end.upperBound...])
    }

    private static func parameters(_ value:String) throws -> (String,[String:String]) {
        let parts = value.components(separatedBy:";").map { $0.trimmingCharacters(in:.whitespaces) }
        var parameters = [String:String]()
        for part in parts.dropFirst() where !part.isEmpty {
            let pieces = part.split(separator:"=", maxSplits:1)
            guard pieces.count == 2 else { throw ComponentAdapterError.invalid }
            let name = pieces[0].trimmingCharacters(in:.whitespaces).lowercased()
            var raw = pieces[1].trimmingCharacters(in:.whitespaces)
            guard parameters[name] == nil else { throw ComponentAdapterError.invalid }
            if raw.hasPrefix("\"") {
                guard raw.count >= 2, raw.hasSuffix("\"") else { throw ComponentAdapterError.invalid }
                raw = String(raw.dropFirst().dropLast())
            }
            parameters[name] = raw
        }
        return (parts[0].lowercased(),parameters)
    }

    private mutating func parse(_ head:MailHeaders,_ data:Data,depth:Int,attachments:Bool,body:Bool) throws {
        let (type,options) = try Self.parameters(head["content-type"])
        let (disposition,params) = try Self.parameters(head["content-disposition"])
        let encoding = head["content-transfer-encoding"].lowercased()
        let named = params.keys.contains(where:{ $0.hasPrefix("filename") }) ||
            options.keys.contains(where:{ $0.hasPrefix("name") })
        let attached = named || !["","inline"].contains(disposition)
        if type.hasPrefix("multipart/"), !attached {
            try budget.consume(depth:depth, bytes:0)
            guard ["multipart/mixed","multipart/alternative","multipart/related"].contains(type),
                  ["","7bit","8bit"].contains(encoding), let boundary = options["boundary"],
                  (1...70).contains(boundary.utf8.count), boundary.utf8.allSatisfy({ (32...126).contains($0) })
            else { throw ComponentAdapterError.unavailable }
            let marker = Data(("--" + boundary).utf8)
            var cursor = data.startIndex, start:Int?, count = 0
            while let hit = data.range(of:marker,in:cursor..<data.endIndex) {
                cursor = hit.upperBound
                guard hit.lowerBound == data.startIndex || data[..<hit.lowerBound].suffix(2).elementsEqual([13,10])
                else { continue }
                let last = data[cursor...].starts(with:[45,45])
                if last { cursor += 2 }
                guard cursor == data.endIndex || data[cursor...].starts(with:[13,10]) else { continue }
                if let start {
                    guard hit.lowerBound >= start+2 else { throw ComponentAdapterError.invalid }
                    let (child,part) = try Self.split(data[start..<(hit.lowerBound-2)])
                    try parse(child,part,depth:depth+1,attachments:attachments,
                              body:body && (count == 0 || type == "multipart/alternative"))
                    count += 1
                }
                if last, count > 0 { return }
                start = cursor + 2
            }
            throw ComponentAdapterError.invalid
        }
        let isText = body && !attached && ["","text/plain","text/html"].contains(type)
        guard isText || attachments && named else {
            try budget.consume(depth:depth,bytes:0)
            return
        }
        let bytes: Data
        switch encoding {
        case "base64":
            let encoded = data.filter { ![13,10,9,32].contains($0) }
            let padding = encoded.suffix(2).filter { $0 == 61 }.count
            try budget.consume(depth:depth,bytes:encoded.count / 4 * 3 - padding)
            guard let decoded = Data(base64Encoded:encoded) else { throw ComponentAdapterError.invalid }
            bytes = decoded
        case "", "7bit","8bit","binary","quoted-printable":
            try budget.consume(depth:depth,bytes:data.count)
            bytes = encoding == "quoted-printable" ? try MailHeaders.quoted(data) : data
        default: throw ComponentAdapterError.unavailable
        }
        if isText {
            guard bytes.count <= 256 << 10, ["","utf-8","us-ascii"].contains(options["charset"]?.lowercased() ?? ""),
                  let string = String(data:bytes,encoding:.utf8) else { throw ComponentAdapterError.unavailable }
            let normalized = Data(string.replacingOccurrences(of:"\r\n",with:"\n").utf8)
            if type == "text/html" { html = html ?? normalized } else { text = text ?? normalized }
        } else {
            var name = params["filename"] ?? options["name"] ?? ""
            if let extended = params["filename*"] ?? options["name*"] {
                guard extended.lowercased().hasPrefix("utf-8''"),
                      let decoded = String(extended.dropFirst(7)).removingPercentEncoding
                else { throw ComponentAdapterError.invalid }
                name = decoded
            }
            let safe = try ContentPartBudget.attachmentName(MailHeaders.decoded(name))
            guard safe.utf8.count <= 255 else { throw ComponentAdapterError.limit }
            files.append(File(name:safe,bytes:bytes))
        }
    }
}
