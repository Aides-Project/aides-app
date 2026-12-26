import Foundation

/// RFC 6352 XML may normalize CRLF to LF and may convert vCard versions.
/// Only edit the actual GET representation. Keep all untouched physical lines,
/// including unknown extensions, folded photos and grouped custom labels.
struct CardDocument: Sendable {
    struct Line: Sendable {
        let physical: String
        let header, key, group, raw: String
        let parameters: [String:[String]]

        init(_ physical: String) throws {
            self.physical = physical
            let text = physical.replacingOccurrences(of: "\r\n ", with: "")
                .replacingOccurrences(of: "\r\n\t", with: "")
            var quoted = false
            var pieces: [String] = []
            var first = text.startIndex
            var separator: String.Index?
            for i in text.indices {
                if text[i] == "\"" { quoted.toggle() }
                if !quoted && (text[i] == ";" || text[i] == ":") {
                    pieces.append(String(text[first..<i]))
                    first = text.index(after: i)
                    if text[i] == ":" { separator = i; break }
                }
            }
            guard let separator, text[..<separator].utf8.count <= 2048, let field = pieces.first,
                  field.wholeMatch(of: /(?:[A-Za-z0-9-]+\.)?[A-Za-z0-9-]+/) != nil else {
                throw ComponentAdapterError.invalid
            }
            header = String(text[...separator])
            raw = String(text[first...])
            let parts = field.uppercased().split(separator: ".")
            key = String(parts.last!)
            group = parts.count == 2 ? String(parts[0]) : ""
            var parsed = [String:[String]]()
            for item in pieces.dropFirst() {
                let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2, pair[0].wholeMatch(of: /[A-Za-z0-9-]+/) != nil else {
                    throw ComponentAdapterError.invalid
                }
                parsed[pair[0].uppercased(),default:[]].append(String(pair[1]).trimmingCharacters(in: CharacterSet(charactersIn:"\"")))
            }
            parameters = parsed
        }

        /// Treat the first ORG component as the organization. Keep the
        /// original escaped department list separate when the name changes.
        var organizationSuffix: String {
            guard key == "ORG" else { return "" }
            var escaped = false
            for i in raw.indices {
                if escaped { escaped = false; continue }
                if raw[i] == "\\" { escaped = true }
                if raw[i] == ";" { return String(raw[i...]) }
            }
            return ""
        }

        func text() throws -> String {
            guard parameters["ENCODING"] == nil,
                  parameters["CHARSET"]?.map({$0.uppercased()}) ?? ["UTF-8"] == ["UTF-8"] else {
                throw ComponentAdapterError.invalid
            }
            let value = raw.dropLast(organizationSuffix.count)
            var result = ""
            var escaped = false
            for c in value {
                if escaped {
                    guard ["\\",",",";","n","N"].contains(c) else { throw ComponentAdapterError.invalid }
                    result.append(c == "n" || c == "N" ? " " : c)
                    escaped = false
                } else if c == "\\" { escaped = true }
                else { result.append(c) }
            }
            if key == "TEL", result.lowercased().hasPrefix("tel:") { result.removeFirst(4) }
            guard !escaped else { throw ComponentAdapterError.invalid }
            try CardDocument.check(result, max:512)
            return result
        }
    }

    let lines: [Line]
    let name, organization: String
    let editable: Bool
    var data: Data { Data((lines.map(\.physical).joined(separator:"\r\n") + "\r\n").utf8) }

    init(_ text: String) throws {
        guard text.utf8.count <= 1 << 20 else { throw ComponentAdapterError.limit }
        let normalized = text.replacingOccurrences(of:"\r\n",with:"\n")
        guard !normalized.contains("\r"), !normalized.contains("\0") else { throw ComponentAdapterError.invalid }
        var fields: [Line] = []
        var current = ""
        for line in normalized.split(separator:"\n",omittingEmptySubsequences:false) {
            guard fields.count < 2048 else { throw ComponentAdapterError.limit }
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                guard !current.isEmpty else { throw ComponentAdapterError.invalid }
                current += "\r\n" + line
            } else {
                if !current.isEmpty { fields.append(try Line(current)) }
                current = String(line)
            }
        }
        if !current.isEmpty { fields.append(try Line(current)) }
        guard fields.first?.physical.uppercased() == "BEGIN:VCARD",
              fields.last?.physical.uppercased() == "END:VCARD",
              !fields.dropFirst().dropLast().contains(where:{ ["BEGIN","END"].contains($0.key) }),
              let fn = fields.first(where: { $0.key == "FN" }) else { throw ComponentAdapterError.invalid }
        let display = try fn.text()
        guard !display.trimmingCharacters(in:.whitespaces).isEmpty else { throw ComponentAdapterError.invalid }
        name = display
        organization = try fields.first(where:{ $0.key == "ORG" })?.text() ?? ""
        lines = fields
        let grouped = Dictionary(grouping:fields,by:\.key)
        let version = grouped["VERSION"]?.first?.raw ?? ""
        let unique = ["VERSION","UID","FN","N","ORG"].allSatisfy { (grouped[$0]?.count ?? 0) <= 1 }
        let unsupported = fields.contains {
            $0.parameters["ENCODING"]?.contains(where:{ $0.uppercased() != "B" }) == true ||
            $0.parameters["CHARSET"]?.contains(where:{ $0.uppercased() != "UTF-8" }) == true ||
            ["X-ADDRESSBOOKSERVER-KIND","KIND"].contains($0.key) && $0.raw.lowercased() != "individual"
        }
        editable = unique && !unsupported && ["3.0","4.0"].contains(version)
            && grouped["UID"]?.first?.raw.isEmpty == false
            && (version != "3.0" || grouped["N"] != nil)
            && (fields.map(\.physical).joined(separator:"\r\n") + "\r\n").utf8.elementsEqual(text.utf8)
    }

    static func check(_ value:String, max:Int) throws {
        guard value.count <= max, value.utf8.count <= max * 4,
              !value.unicodeScalars.contains(where:{ CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl })
        else { throw ComponentAdapterError.invalid }
    }

    static func validate(_ value:String, field:String) throws {
        guard !value.isEmpty, value == value.trimmingCharacters(in:.whitespacesAndNewlines) else {
            throw ComponentAdapterError.invalid
        }
        switch field {
        case "phone":
            guard value.wholeMatch(of:/\+?[0-9() .-]{1,63}/) != nil, value.contains(where:\.isNumber) else {
                throw ComponentAdapterError.invalid
            }
        case "email":
            guard value.utf8.count <= 254,
                  value.wholeMatch(of:/[a-zA-Z0-9._+%-]{1,64}@[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+/) != nil else {
                throw ComponentAdapterError.invalid
            }
        case "name", "organization": try check(value,max:field == "name" ? 128 : 256)
        default: throw ComponentAdapterError.invalid
        }
    }

    struct Detail: Sendable {
        let label, value: String
    }

    func details(_ field:String) throws -> [Detail] {
        guard ["phone","email"].contains(field) else { throw ComponentAdapterError.invalid }
        let matches = lines.filter { $0.key == (field == "phone" ? "TEL" : "EMAIL") }
        guard matches.count <= 64 else { throw ComponentAdapterError.limit }
        return try matches.map { item in
            let labels = item.group.isEmpty ? [] : lines.filter { $0.group == item.group && $0.key == "X-ABLABEL" }
            let label = try labels.first?.text() ?? item.parameters["TYPE"]?.joined(separator:", ") ?? ""
            try Self.check(label,max:256)
            let value = try item.text()
            guard labels.count <= 1, !value.isEmpty else { throw ComponentAdapterError.invalid }
            return Detail(label:label,value:value)
        }
    }

    /// Fold at scalar boundaries, counting continuation whitespace in 75 octets.
    static func fold(_ text:String) -> String {
        var output = ""
        var bytes = 0
        for scalar in text.unicodeScalars {
            if bytes + scalar.utf8.count > 75 { output += "\r\n "; bytes = 1 }
            output.unicodeScalars.append(scalar)
            bytes += scalar.utf8.count
        }
        return output
    }

    static func escape(_ text:String) -> String {
        text.replacingOccurrences(of:"\\",with:"\\\\")
            .replacingOccurrences(of:";",with:"\\;").replacingOccurrences(of:",",with:"\\,")
    }

    static func create(id:UUID, name:String, organization:String, phone:String, email:String) throws -> Self {
        try validate(name,field:"name")
        var lines = ["BEGIN:VCARD","VERSION:3.0","UID:" + id.uuidString,"FN:" + escape(name),"N:;;;;"]
        for (field,key,value) in [("organization","ORG",organization),("phone","TEL",phone),("email","EMAIL",email)]
            where !value.isEmpty {
            try validate(value,field:field)
            lines.append(key + ":" + escape(value))
        }
        return try Self((lines + ["END:VCARD"]).map(fold).joined(separator:"\r\n") + "\r\n")
    }

    func changing(field:String, index:Int, previous:String, value:String) throws -> Self {
        guard editable else { throw ComponentAdapterError.denied }
        try Self.validate(value,field:field)
        guard let key = ["name":"FN","organization":"ORG","phone":"TEL","email":"EMAIL"][field],
              (0...64).contains(index) else { throw ComponentAdapterError.invalid }
        let multi = field == "phone" || field == "email"
        let matches = lines.indices.filter { lines[$0].key == key }
        var output = lines.map(\.physical)
        guard multi || index == 0, index <= matches.count, previous != value else { throw ComponentAdapterError.conflict }
        if matches.isEmpty || (multi && index == 0) {
            guard previous.isEmpty, matches.count < 64 else { throw ComponentAdapterError.conflict }
            output.insert(Self.fold(key + ":" + Self.escape(value)),at:lines.count-1)
        } else {
            let position = matches[multi ? index - 1 : 0]
            let line = lines[position]
            guard try line.text().utf8.elementsEqual(previous.utf8),
                  !line.raw.contains("\\n"), !line.raw.contains("\\N"),
                  line.parameters["ALTID"] == nil else { throw ComponentAdapterError.conflict }
            var updated = Self.escape(value)
            if key == "TEL", line.raw.lowercased().hasPrefix("tel:") {
                guard !line.raw.contains(";"), !value.contains(" ") else { throw ComponentAdapterError.denied }
                updated = "tel:" + value
            } else if line.parameters["VALUE"]?.contains(where:{ $0.lowercased() == "uri" }) == true {
                throw ComponentAdapterError.denied
            }
            output[position] = Self.fold(line.header + updated + line.organizationSuffix)
        }
        let new = try Self(output.joined(separator:"\r\n") + "\r\n")
        guard new.editable else { throw ComponentAdapterError.denied }
        return new
    }
}
