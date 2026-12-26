import AidesCore
import Foundation

/// Use Google body indices, never a grapheme count or a search-and-replace.
struct DocsSnapshot {
    struct Paragraph {
        let tab, name, text, style: String
        let ordinal, index: Int
        let editable: Bool
        let runs: [CJ]

        func slice(_ start: Int, _ end: Int) throws -> (String, String, String) {
            let upper = end == 0 ? text.utf16.count : end
            guard start >= 0, start <= upper, upper <= text.utf16.count,
                  let range = Range(NSRange(location:start,length:upper-start),in:text)
            else { throw ComponentAdapterError.invalid }
            return (String(text[..<range.lowerBound]),String(text[range]),String(text[range.upperBound...]))
        }
    }

    let id, title: String
    let revision: String?
    private(set) var paragraphs: [Paragraph] = []
    private var tabs = Set<String>()
    private var tables = [String:CJ]()

    init(_ value: CJ, id: String) throws {
        guard value["documentId"] == .string(id), let title = value["title"]?.stringValue,
              !title.isEmpty, title.utf8.count <= 1024, let roots = value["tabs"]?.arrayValue, !roots.isEmpty
        else { throw ComponentAdapterError.denied }
        self.id = id
        self.title = title
        // The default for viewers omits suggestions. Only the inline representation
        // has the offsets required by documents.batchUpdate.
        revision = value["suggestionsViewMode"] == .string("SUGGESTIONS_INLINE")
            ? value["revisionId"]?.stringValue.flatMap { (1...2048).contains($0.utf8.count) ? $0 : nil }
            : nil
        try visit(roots)
    }

    private mutating func visit(_ nodes: [CJ]) throws {
        for node in nodes {
            guard let tab = node["tabId"]?.stringValue, tab.wholeMatch(of: /[A-Za-z0-9_.-]{1,128}/) != nil,
                  tabs.insert(tab).inserted, tabs.count <= 200, let name = node["title"]?.stringValue,
                  name.utf8.count <= 512,
                  let content = node["documentTab"]?["body"]?["content"]?.arrayValue
            else { throw ComponentAdapterError.invalid }
            var ordinal = 0, last = 0
            for element in content {
                if let table = element["table"], let index = element["startIndex"]?.intValue {
                    tables[tab + ":" + String(index)] = table
                }
                guard let p = element["paragraph"] else { continue }
                guard let index = element["startIndex"]?.intValue, index > 0, index >= last,
                      let end = element["endIndex"]?.intValue, end > index, end <= 10_000_000,
                      let runs = p["elements"]?.arrayValue, !runs.isEmpty,
                      paragraphs.count < 20_000 else { throw ComponentAdapterError.invalid }
                last = end
                ordinal += 1
                let style = p["paragraphStyle"]?["namedStyleType"]?.stringValue ?? "NORMAL_TEXT"
                guard style.utf8.count <= 64 else { throw ComponentAdapterError.invalid }
                var text = "", pos = index
                var plain = p["suggestedParagraphStyleChanges"] == nil && p["positionedObjectIds"] == nil
                for item in runs {
                    guard let run = item["textRun"], let part = run["content"]?.stringValue else {
                        plain = false
                        text += "\u{fffc}"
                        continue
                    }
                    if item["startIndex"] != .int(pos) || run["suggestedInsertionIds"] != nil ||
                        run["suggestedDeletionIds"] != nil || run["suggestedTextStyleChanges"] != nil ||
                        run["textStyle"]?["link"] != nil { plain = false }
                    pos += part.utf16.count
                    if item["endIndex"] != .int(pos) { plain = false }
                    text += part
                }
                plain = plain && pos == end && text.hasSuffix("\n")
                if text.hasSuffix("\n") { text.removeLast() }
                paragraphs.append(Paragraph(tab:tab,name:name,text:text,style:style,ordinal:ordinal,index:index,
                    editable:plain && revision != nil && text.utf8.count <= 4096,runs:runs))
            }
            if let child = node["childTabs"] {
                guard let children = child.arrayValue else { throw ComponentAdapterError.invalid }
                try visit(children)
            }
        }
    }

    func read(_ input: CJ) throws -> CJ {
        let tab = input["tab"]?.stringValue ?? "", heading = input["heading"]?.stringValue ?? ""
        let n = input["paragraph"]?.intValue ?? 0, offset = input["offset"]?.intValue ?? 0
        let start = input["start"]?.intValue ?? 0, end = input["end"]?.intValue ?? 0
        guard tab.isEmpty || tabs.contains(tab), (n == 0 || !tab.isEmpty),
              (start == 0 && end == 0) || n > 0, offset >= 0, offset <= 20_000
        else { throw ComponentAdapterError.invalid }
        var matches = [Paragraph](), current = "", included = false
        for p in paragraphs where tab.isEmpty || p.tab == tab {
            if current != p.tab { current = p.tab; included = false }
            if p.style.hasPrefix("HEADING_") || p.style == "TITLE" { included = p.text == heading }
            if (heading.isEmpty || included) && (n == 0 || n == p.ordinal) { matches.append(p) }
        }
        var items = [CJ](), size = 0
        for p in matches.dropFirst(offset).prefix(12) {
            let selection = try p.slice(start,end).1
            let excerpt = String(selection.prefix(768))
            guard excerpt.utf8.count <= 4096 else { throw ComponentAdapterError.limit }
            let item: CJ = .object(["tab":.string(p.tab),"name":.string(p.name),"style":.string(p.style),
                "paragraph":.int(p.ordinal),"text":.string(excerpt),"editable":.bool(p.editable),
                "length":.int(p.text.utf16.count),"partial":.bool(excerpt.utf8.count < selection.utf8.count)])
            size += try JSONEncoder().encode(item).count
            if size > 6_000 && !items.isEmpty { break }
            items.append(item)
        }
        let next = offset + items.count
        if next < matches.count, var last = items.last?.objectValue {
            last["next"] = .int(next)
            items[items.count - 1] = .object(last)
        }
        return .object(["id":.string(id),"title":.string(title),"items":.array(items),
                        "next":.int(next < matches.count ? next : 0)])
    }

    struct Patch {
        let target: Paragraph
        let mode, before, after, revision: String
        let requests: [CJ]
        let lower, upper: Int

        var body: CJ {
            .object(["requests":.array(requests),"writeControl":.object(["requiredRevisionId":.string(revision)])])
        }

        func verify(_ snapshot: DocsSnapshot, receipt: CJ) throws {
            guard let rev = snapshot.revision, rev != revision,
                  receipt["writeControl"]?["requiredRevisionId"] == .string(rev),
                  let replies = receipt["replies"]?.arrayValue, replies.count == requests.count,
                  replies.allSatisfy({ $0.objectValue != nil && $0["error"] == nil }),
                  let p = snapshot.paragraphs.first(where: { $0.tab == target.tab && $0.index == target.index })
            else { throw ComponentAdapterError.unknown }
            switch mode {
            case "table":
                let table = snapshot.tables[target.tab + ":" + String(upper+1)]
                guard table?["rows"] == requests[0]["insertTable"]?["rows"],
                      table?["columns"] == requests[0]["insertTable"]?["columns"], p.text == before
                else { throw ComponentAdapterError.unknown }
            case "bold", "italic", "underline":
                let hits = p.runs.filter {
                    ($0["startIndex"]?.intValue ?? upper) < upper && ($0["endIndex"]?.intValue ?? lower) > lower
                }
                guard p.editable, p.text == before, !hits.isEmpty,
                      hits.allSatisfy({ $0["textRun"]?["textStyle"]?[mode] == .bool(true) })
                else { throw ComponentAdapterError.unknown }
            default:
                guard p.text.utf8.elementsEqual(after.utf8) else { throw ComponentAdapterError.unknown }
            }
        }
    }

    func patch(_ input: CJ) throws -> Patch {
        guard let revision, let tab = input["tab"]?.stringValue, let ordinal = input["paragraph"]?.intValue,
              let p = paragraphs.first(where: { $0.tab == tab && $0.ordinal == ordinal }), p.editable
        else { throw ComponentAdapterError.denied }
        guard let mode = input["mode"]?.stringValue, let start = input["start"]?.intValue,
              let end = input["end"]?.intValue, let text = input["text"]?.stringValue,
              let rows = input["rows"]?.intValue, let columns = input["columns"]?.intValue,
              (1...10).contains(rows), (1...10).contains(columns), text.utf8.count <= 2048,
              !text.unicodeScalars.contains(where: { $0.value < 32 || (0xe000...0xf8ff).contains($0.value) }),
              !text.contains(where: \.isNewline)
        else { throw ComponentAdapterError.invalid }
        let (prefix,selected,suffix) = try p.slice(start,end)
        let lower = p.index + start, upper = lower + selected.utf16.count
        let range: CJ = .object(["tabId":.string(tab),"startIndex":.int(lower),"endIndex":.int(upper)])
        func location(_ i: Int) -> CJ { .object(["tabId":.string(tab),"index":.int(i)]) }
        var requests = [CJ](), after = p.text
        switch mode {
        case "append", "replace":
            guard !text.isEmpty else { throw ComponentAdapterError.invalid }
            if mode == "replace" {
                guard !selected.isEmpty, !text.utf8.elementsEqual(selected.utf8) else { throw ComponentAdapterError.invalid }
                requests.append(.object(["deleteContentRange":.object(["range":range])]))
                after = prefix + text + suffix
            } else {
                guard start == 0 && end == 0 else { throw ComponentAdapterError.invalid }
                after += text
            }
            requests.append(.object(["insertText":.object(["text":.string(text),
                "location":location(mode == "append" ? upper : lower)])]))
        case "bold", "italic", "underline":
            guard !selected.isEmpty, text.isEmpty else { throw ComponentAdapterError.invalid }
            requests.append(.object(["updateTextStyle":.object(["range":range,"fields":.string(mode),
                "textStyle":.object([mode:.bool(true)])])]))
            after = selected
        case "table":
            guard start == 0, end == 0, text.isEmpty else { throw ComponentAdapterError.invalid }
            requests.append(.object(["insertTable":.object(["rows":.int(rows),"columns":.int(columns),
                                                            "location":location(upper)])]))
            after = "\(rows) × \(columns)"
        default: throw ComponentAdapterError.invalid
        }
        guard after.utf8.count <= 4096 else { throw ComponentAdapterError.limit }
        return Patch(target:p,mode:mode,before:p.text,after:after,revision:revision,requests:requests,lower:lower,upper:upper)
    }
}
