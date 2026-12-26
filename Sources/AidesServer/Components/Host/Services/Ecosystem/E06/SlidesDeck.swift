import AidesCore
import Foundation

/// Only genuine slide pages enter the address space. Never request notes,
/// masters, comments, image URLs, linked objects or raw speaker content.
struct SlidesDeck {
    static let pageMask = ["objectId","pageType","pageElements(objectId,shape(shapeType,placeholder(type),text(textElements(textRun(content),autoText(type))),shapeProperties(shapeBackgroundFill(propertyState,solidFill(color(rgbColor,themeColor),alpha)))))"]
    static let outlineMask = ["presentationId","title","revisionId","slides(objectId,pageType,pageElements(objectId,shape(placeholder(type),text(textElements(textRun(content))))))"]
    static let identityMask = ["presentationId","title","revisionId","slides(objectId,pageType)"]
    static let editMask = ["presentationId","title","revisionId","slides(" + pageMask.joined(separator:",") + ")"]

    let id, title, revision: String
    let pages: [CJ]
    let order: [String]

    init(_ raw: CJ, id: String) throws {
        guard GoogleOfficeFile.valid(id), raw["presentationId"] == .string(id),
              let title = raw["title"]?.stringValue, (1...1024).contains(title.utf8.count),
              raw["revisionId"] == nil || raw["revisionId"]?.stringValue != nil,
              let pages = (raw["slides"] ?? .array([])).arrayValue, pages.count <= 1000,
              raw["error"] == nil else { throw ComponentAdapterError.invalid }
        var seen = Set<String>(), order = [String]()
        for page in pages {
            let slide = try Self.objectID(page)
            guard seen.insert(slide).inserted else { throw ComponentAdapterError.invalid }
            order.append(slide)
            for element in try Self.elements(page) {
                guard seen.insert(try Self.objectID(element)).inserted else { throw ComponentAdapterError.invalid }
            }
        }
        self.id = id
        self.title = title
        revision = raw["revisionId"]?.text ?? ""
        self.pages = pages
        self.order = order
    }

    static func objectID(_ object: CJ) throws -> String {
        // Historic Google slide IDs include the single character "p".
        guard let id = object["objectId"]?.stringValue,
              id.wholeMatch(of:/[a-zA-Z0-9_][a-zA-Z0-9_:-]{0,99}/) != nil
        else { throw ComponentAdapterError.invalid }
        return id
    }

    static func elements(_ page: CJ) throws -> [CJ] {
        guard page["pageType"] == nil || page["pageType"] == .string("SLIDE"),
              page["notesProperties"] == nil, page["layoutProperties"] == nil, page["masterProperties"] == nil,
              let elements = (page["pageElements"] ?? .array([])).arrayValue else { throw ComponentAdapterError.invalid }
        return elements
    }

    func selected(_ slide: String) throws -> CJ {
        guard let index = order.firstIndex(of:slide) else { throw ComponentAdapterError.conflict }
        return pages[index]
    }

    static func text(_ element: CJ) throws -> String {
        guard let runs = (element["shape"]?["text"]?["textElements"] ?? .array([])).arrayValue
        else { throw ComponentAdapterError.invalid }
        var value = ""
        for run in runs {
            if let part = run["textRun"] {
                guard let string = part["content"]?.stringValue else { throw ComponentAdapterError.invalid }
                value += string
            }
        }
        if value.hasSuffix("\n") { value.removeLast() }
        return value
    }

    func outline(batch: Int) throws -> CJ {
        let start = try Self.offset(batch)
        var rows = [CJ]()
        for (index,page) in pages.enumerated().dropFirst(start).prefix(10) {
            let elements = try Self.elements(page)
            let labels = try elements.map { try Self.text($0) }
            let titleIndex = elements.firstIndex {
                ["TITLE","CENTERED_TITLE"].contains($0["shape"]?["placeholder"]?["type"]?.text)
            }
            let title = titleIndex.map { labels[$0] } ?? labels.first(where:{ !$0.isEmpty }) ?? ""
            rows.append(.object(["slide":.string(order[index]),"position":.int(index+1),
                                 "title":.string(Self.excerpt(title,256)), "partial":.bool(title.utf8.count > 256)]))
        }
        return .object(["id":.string(id),"title":.string(title),"count":.int(order.count),
                        "editable":.bool(!revision.isEmpty),"more":.bool(start+10 < order.count),"slides":.array(rows)])
    }

    static func excerpt(_ value: String, _ bytes: Int) -> String {
        var result = "", count = 0
        for c in value {
            count += String(c).utf8.count
            if count > bytes { break }
            result.append(c)
        }
        return result
    }

    static func offset(_ batch: Int) throws -> Int {
        guard (1...100).contains(batch) else { throw ComponentAdapterError.invalid }
        return (batch-1)*10
    }

    func detail(_ page: CJ, slide: String, batch: Int) throws -> CJ {
        let start = try Self.offset(batch)
        guard let index = order.firstIndex(of:slide), try Self.objectID(page) == slide else {
            throw ComponentAdapterError.conflict
        }
        let elements = try Self.elements(page)
        let ids = try elements.map(Self.objectID)
        guard Set(ids).count == ids.count, elements.count <= 1000 else { throw ComponentAdapterError.limit }
        let rows = try elements.dropFirst(start).prefix(10).map { element -> CJ in
            let text = try Self.text(element)
            return .object(["shape":.string(try Self.objectID(element)), "text":.string(Self.excerpt(text,1024)),
                            "partial":.bool(text.utf8.count > 1024),
                            "kind":.string(element["shape"]?["shapeType"]?.text ?? "OTHER")])
        }
        return .object(["slide":.string(slide),"position":.int(index+1),
                        "more":.bool(start+10 < elements.count),"objects":.array(rows)])
    }
}
