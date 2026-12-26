import AidesCore
import Foundation

/// The visible page may omit cards. Never compute a remote gap from its order.
/// The placement read supplies both real neighbours and the version of the gap.
struct ProjectTrelloSnapshot {
    let fields: ComponentJSON
    let page: ComponentJSON
    let lists: [ComponentJSON]
    var cards: [ComponentJSON] { page.items("items") }
    var resource: String { fields.text("resource") }

    private static func valid(_ id: String) -> Bool { id.wholeMatch(of: /[0-9a-f]{24}/) != nil }
    private static func version(_ id: String) -> Bool { id.wholeMatch(of: /[0-9a-f]{64}/) != nil }

    init?(fields: ComponentJSON, cards page: ComponentJSON, sections: ComponentJSON? = nil) {
        let cards = page.items("items")
        guard fields.text("resource").wholeMatch(of: /trello\.[0-9a-f]{24}\.[0-9a-f]{24}/) != nil,
              fields["resource"] == page["resource"], ["ok", "partial"].contains(page.text("status")),
              !page.text("project").isEmpty, ["private","org","enterprise","public"].contains(page.text("visibility")),
              (1...25).contains(cards.count), Set(cards.map(\.fieldID)).count == cards.count,
              cards.allSatisfy({ card in
                  Self.valid(card.fieldID) && Self.valid(card.text("section")) && !card.text("sectionName").isEmpty &&
                  Self.version(card.text("version")) && !card.text("title").isEmpty &&
                  ["open","completed"].contains(card.text("state"))
              }) else { return nil }
        self.fields = fields
        self.page = page
        lists = sections?.items("items") ?? []
        if let sections {
            guard matches(sections), (1...500).contains(lists.count), Set(lists.map(\.fieldID)).count == lists.count,
                  lists.allSatisfy({ Self.valid($0.fieldID) && !$0.text("title").isEmpty }),
                  cards.allSatisfy({ card in
                      lists.contains { $0["id"] == card["section"] && $0["title"] == card["sectionName"] }
                  }) else { return nil }
        }
    }

    func matches(_ result: ComponentJSON) -> Bool {
        result.text("status") == "ok" && result["resource"] == page["resource"] &&
            result["project"] == page["project"] && result["visibility"] == page["visibility"]
    }

    func placement(_ id: String, section: String, after: String) -> ComponentJSON? {
        guard cards.contains(where: { $0.fieldID == id }), lists.contains(where: { $0.fieldID == section }),
              id != after, after == "top" || cards.contains(where: { $0.fieldID == after && $0.text("section") == section })
        else { return nil }
        return .object(["resource":.string(resource), "id":.string(id), "section":.string(section), "after":.string(after)])
    }

    /// Only the submitted read, its one result and the original selected
    /// card can produce the immutable move arguments.
    func move(request: ComponentJSON, preview: ComponentJSON) -> ComponentJSON? {
        let id = request.fieldID, section = request.text("section"), after = request.text("after")
        guard request == placement(id, section: section, after: after), matches(preview),
              preview.items("items").count == 1, let row = preview.items("items").first,
              let card = cards.first(where: { $0.fieldID == id }),
              row.fieldID == id, row["version"] == card["version"], row["previous"] == card["title"],
              row["title"] == card["title"], row.text("section") == section,
              row["sectionName"] == lists.first(where: { $0.fieldID == section })?["title"],
              row.text("after") == after, row.text("afterName") == (after == "top" ? "top" :
                  cards.first(where: { $0.fieldID == after })?.text("title")),
              Self.version(row.text("positionVersion")), !row.text("beforeName").isEmpty else { return nil }
        let before = row.text("before")
        guard before != id, before != after, before == "bottom" ? row.text("beforeName") == "bottom" : Self.valid(before)
        else { return nil }
        if let neighbour = cards.first(where: { $0.fieldID == before }),
           neighbour["section"] != row["section"] || neighbour["title"] != row["beforeName"] { return nil }
        var input = request
        for key in ["version","previous","sectionName","afterName","before","beforeName","positionVersion"] {
            input = input.updating(key,row[key])
        }
        return input
    }

    func verified(_ request: ComponentJSON, result: ComponentJSON) -> Bool {
        guard matches(result), result.flag("verified"), result.items("items").count == 1,
              let row = result.items("items").first, row.fieldID == request.fieldID,
              cards.contains(where: { $0.fieldID == row.fieldID && $0["version"] == request["version"] }),
              row["title"] == request["previous"], row["section"] == request["section"],
              row["sectionName"] == request["sectionName"], Self.version(row.text("version"))
        else { return false }
        return request["resource"] == result["resource"]
    }
}
