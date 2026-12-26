import Foundation

/// Parse only the fields we actually consume. Preserve all other properties,
/// components, alarms and parameter spelling when editing an existing object.
struct CalLine: Sendable {
    let raw, key, value: String
    let fields: [String]
    let params: [String:String]

    init(_ raw: String) throws {
        self.raw = raw
        var parts = [String](), quoted = false
        var start = raw.startIndex, split: String.Index?
        for i in raw.indices {
            let c = raw[i]
            if c == "\"" { quoted.toggle() }
            if !quoted && (c == ":" || c == ";") {
                parts.append(String(raw[start..<i]))
                start = raw.index(after:i)
                if c == ":" { split = start; break }
            }
        }
        guard let split, let first = parts.first, first.wholeMatch(of:/[A-Za-z0-9-]{1,128}/) != nil,
              parts.count <= 64 else { throw ComponentAdapterError.invalid }
        key = first.uppercased()
        fields = Array(parts.dropFirst())
        var dictionary = [String:String]()
        for field in fields {
            let pair = field.split(separator:"=",maxSplits:1,omittingEmptySubsequences:false)
            guard pair.count == 2, pair[0].wholeMatch(of:/[A-Za-z0-9-]+/) != nil,
                  dictionary.updateValue(String(pair[1]),forKey:pair[0].uppercased()) == nil
            else { throw ComponentAdapterError.invalid }
        }
        params = dictionary
        value = String(raw[split...])
    }

    func replacing(_ value: String, key: String? = nil) throws -> CalLine {
        try CalLine(([key ?? self.key] + fields).joined(separator:";") + ":" + value)
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of:"\\",with:"\\\\")
            .replacingOccurrences(of:";",with:"\\;").replacingOccurrences(of:",",with:"\\,")
    }

    var title: String {
        var output = "", slash = false
        for c in value {
            if slash {
                if c == "n" || c == "N" { output.append(" ") }
                else {
                    if !["\\", ",", ";"].contains(c) { output.append("\\") }
                    output.append(c)
                }
                slash = false
            } else if c == "\\" { slash = true }
            else { output.append(c) }
        }
        if slash { output.append("\\") }
        return output
    }

    var folded: String {
        var result = "", width = 0
        for scalar in raw.unicodeScalars {
            let n = scalar.utf8.count
            if width + n > 75 { result += "\r\n "; width = 1 }
            result.unicodeScalars.append(scalar)
            width += n
        }
        return result + "\r\n"
    }
}

struct CalEvent: Sendable {
    var lines: [CalLine]
    var alarms: [CalLine]
    func all(_ key: String) -> [CalLine] { lines.filter { $0.key == key } }
    subscript(_ key: String) -> CalLine? { lines.first { $0.key == key } }
    func required(_ key: String) throws -> CalLine {
        guard let value = self[key], !value.value.isEmpty else { throw ComponentAdapterError.invalid }
        return value
    }
    mutating func set(_ line: CalLine) {
        if let i = lines.firstIndex(where:{ $0.key == line.key }) { lines[i] = line }
        else { lines.append(line) }
    }
    var title: String { self["SUMMARY"]?.title ?? "" }
    var cancelled: Bool { self["STATUS"]?.value.uppercased() == "CANCELLED" }
    var recurring: Bool { self["RRULE"] != nil || self["RDATE"] != nil }
    var scheduled: Bool { self["ATTENDEE"] != nil || self["ORGANIZER"] != nil }

    func validate() throws {
        for key in ["UID","DTSTART","DTEND","DURATION","DTSTAMP","RECURRENCE-ID","SUMMARY",
                    "STATUS","SEQUENCE","ORGANIZER","RRULE","LAST-MODIFIED"] {
            guard all(key).count <= 1 else { throw ComponentAdapterError.invalid }
        }
        guard self["EXRULE"] == nil, self["RECURRENCE-ID"]?.params["RANGE"] == nil,
              self["RECURRENCE-ID"] == nil || (!recurring && self["EXDATE"] == nil),
              self["DTEND"] == nil || self["DURATION"] == nil,
              title.utf8.count <= 1024, !title.unicodeScalars.contains(where:{ $0.properties.isBidiControl }),
              all("ATTENDEE").count <= 10000 else { throw ComponentAdapterError.invalid }
    }
}

struct CalDocument: Sendable {
    let outer: [CalLine]
    var events: [CalEvent]
    let master: Int
    let uid: String

    init(_ text: String) throws {
        let invalid = ComponentAdapterError.invalid
        guard text.utf8.count <= 512 << 10 else { throw ComponentAdapterError.limit }
        var unfolded = [String]()
        for part in text.replacingOccurrences(of:"\r\n",with:"\n").split(separator:"\n",omittingEmptySubsequences:false) {
            guard !part.unicodeScalars.contains(where:{ $0 != "\t" && CharacterSet.controlCharacters.contains($0) })
            else { throw invalid }
            if part.first == " " || part.first == "\t" {
                guard !unfolded.isEmpty else { throw invalid }
                unfolded[unfolded.count-1].append(contentsOf:part.dropFirst())
            } else if !part.isEmpty { unfolded.append(String(part)) }
        }
        guard unfolded.first?.uppercased() == "BEGIN:VCALENDAR",
              unfolded.last?.uppercased() == "END:VCALENDAR", unfolded.count <= 8192 else { throw invalid }
        var stack = ["VCALENDAR"], outer = [CalLine](), events = [CalEvent]()
        var version = false
        for raw in unfolded.dropFirst().dropLast() {
            let line = try CalLine(raw)
            let component = line.value.uppercased()
            if line.key == "BEGIN" {
                guard stack.count < 8, line.fields.isEmpty else { throw invalid }
                if component == "VEVENT" {
                    guard stack.count == 1, events.count < 256 else { throw invalid }
                    events.append(CalEvent(lines:[],alarms:[]))
                    stack.append(component)
                    continue
                }
                guard component != "VCALENDAR", !["VTODO","VJOURNAL","VFREEBUSY"].contains(component) else { throw invalid }
                stack.append(component)
            }
            if line.key == "END" {
                guard stack.count > 1, component == stack.last, line.fields.isEmpty else { throw invalid }
                if component == "VEVENT" { stack.removeLast(); continue }
            }
            if stack.count == 1 {
                guard line.key != "METHOD" else { throw invalid }
                if line.key == "VERSION" {
                    guard !version, line.value == "2.0" else { throw invalid }
                    version = true
                }
            }
            if stack.dropFirst().first == "VEVENT" {
                if stack.count == 2 { events[events.count-1].lines.append(line) }
                else { events[events.count-1].alarms.append(line) }
            } else { outer.append(line) }
            if line.key == "END" { stack.removeLast() }
        }
        let masters = events.indices.filter { events[$0]["RECURRENCE-ID"] == nil }
        guard stack.count == 1, version, masters.count == 1, let index = masters.first,
              events.count == 1 || events[index].recurring else { throw invalid }
        let identifier = try events[index].required("UID").value
        guard identifier.utf8.count <= 1024 else { throw invalid }
        for event in events {
            try event.validate()
            guard try event.required("UID").value.utf8.elementsEqual(identifier.utf8) else { throw invalid }
        }
        self.uid = identifier
        self.outer = outer
        self.events = events
        master = index
    }

    var text: String {
        var result = "BEGIN:VCALENDAR\r\n" + outer.map(\.folded).joined()
        for event in events {
            result += "BEGIN:VEVENT\r\n"
            result += (event.lines + event.alarms).map(\.folded).joined()
            result += "END:VEVENT\r\n"
        }
        return result + "END:VCALENDAR\r\n"
    }
}
