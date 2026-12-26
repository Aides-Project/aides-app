import AidesCore
import Foundation

/// A single board response pins the visible lists, members and ordering.
struct TrelloBoard: Sendable {
    let name: String
    let visibility: String
    let version: String
    let lists: [String:String]
    let sections: [String]
    let members: [String:String]
    let cards: [TrelloCard]
    let partial: Bool

    init(_ raw: CJ, scope: TrelloScope, includeCards: Bool) throws {
        guard raw["id"] == .string(scope.board), raw["idOrganization"] == .string(scope.workspace),
              raw["closed"] == .bool(false), let level = raw["prefs"]?["permissionLevel"]?.stringValue,
              ["private","org","enterprise","public"].contains(level),
              let memberships = raw["memberships"]?.arrayValue, let people = raw["members"]?.arrayValue,
              memberships.count <= 1000, people.count <= 1000
        else { throw ComponentAdapterError.denied }
        name = try TrelloScope.label(raw["name"]?.stringValue)
        visibility = level
        var names = [String:String](), roles = [String:String]()
        for m in memberships {
            let id = try TrelloScope.id(m["idMember"]?.stringValue)
            guard m["deactivated"] == .bool(false), m["unconfirmed"] == .bool(false),
                  let role = m["memberType"]?.stringValue, ["admin","normal","observer"].contains(role) else { continue }
            guard roles.updateValue(role,forKey:id) == nil else { throw ComponentAdapterError.invalid }
        }
        for person in people {
            let id = try TrelloScope.id(person["id"]?.stringValue)
            guard roles[id] != nil else { continue }
            let label = try TrelloScope.label(person["fullName"]?.stringValue)
            guard names.updateValue(label,forKey:id) == nil else { throw ComponentAdapterError.invalid }
        }
        guard names[scope.subject] != nil, !scope.writing || roles[scope.subject] != "observer"
        else { throw ComponentAdapterError.denied }
        members = names
        guard let columns = raw["lists"]?.arrayValue, columns.count <= 500 else { throw ComponentAdapterError.invalid }
        var order = [String](), open = [String:String]()
        for list in columns {
            let id = try TrelloScope.id(list["id"]?.stringValue)
            guard list["idBoard"] == .string(scope.board), list["closed"] == .bool(false), open[id] == nil
            else { throw ComponentAdapterError.conflict }
            open[id] = try TrelloScope.label(list["name"]?.stringValue)
            order.append(id)
        }
        sections = order
        lists = open
        version = try scope.version(.object(["board":.string(name),"visibility":.string(level),
            "members":.object(names.mapValues(CJ.string)),"roles":.object(roles.mapValues(CJ.string)),
            "lists":.object(open.mapValues(CJ.string)),"commenting":raw["prefs"]?["comments"] ?? .null]))
        guard includeCards else { cards = []; partial = false; return }
        guard let rows = raw["cards"]?.arrayValue, rows.count <= 1000 else { throw ComponentAdapterError.limit }
        // A capped response cannot establish absence of another card in a gap.
        partial = rows.count == 1000
        var seen = Set<String>(), decoded = [TrelloCard]()
        for row in rows {
            let card = try TrelloCard(row,board:scope.board)
            guard !card.closed, open[card.section] != nil, seen.insert(card.id).inserted
            else { throw ComponentAdapterError.conflict }
            decoded.append(card)
        }
        let indices = Dictionary(uniqueKeysWithValues:order.enumerated().map { ($1,$0) })
        cards = decoded.sorted {
            if $0.section == $1.section { return $0.pos == $1.pos ? $0.id < $1.id : $0.pos < $1.pos }
            return indices[$0.section,default:0] < indices[$1.section,default:0]
        }
    }

    func selected(_ id: String) throws -> TrelloCard {
        guard let card = cards.first(where: { $0.id == id }) else { throw ComponentAdapterError.conflict }
        return card
    }

    func result(_ scope: TrelloScope, _ items: [CJ], asOf: Date, next: Int? = nil,
                truncated: Bool = false) -> CJ {
        let clipped = partial || truncated || next != nil
        var response: [String:CJ] = [
            "resource":.string(scope.resource),"project":.string(name),"visibility":.string(visibility),
            "items":.array(items),"status":.string(clipped ? "partial" : items.isEmpty ? "empty" : "ok"),
            "asOf":.string(asOf.ISO8601Format())
        ]
        if scope.operation == "sections" { response["projectVersion"] = .string(version) }
        if let next { response["next"] = .string(String(next)) }
        if scope.writing { response["verified"] = .bool(true) }
        return .object(response)
    }
}

struct TrelloCard: Sendable {
    let id: String
    let name: String
    let section: String
    let link: String
    let closed: Bool
    let completed: Bool
    let pos: Double
    let updated: String
    let members: [String]
    let labels: String
    let due: Date?
    let dueKind: String
    let raw: CJ

    init(_ row: CJ, board: String) throws {
        guard row["idBoard"] == .string(board) else { throw ComponentAdapterError.denied }
        id = try TrelloScope.id(row["id"]?.stringValue)
        section = try TrelloScope.id(row["idList"]?.stringValue)
        name = try TrelloScope.label(row["name"]?.stringValue)
        guard let closed = row["closed"]?.boolValue, let done = row["dueComplete"]?.boolValue,
              case .number(let pos) = row["pos"], pos.isFinite,
              let short = row["shortLink"]?.stringValue, short.wholeMatch(of:/[a-zA-Z0-9]{8}/) != nil,
              let date = row["dateLastActivity"]?.stringValue, TrelloDate.instant(date) != nil,
              let ids = row["idMembers"]?.arrayValue, ids.count <= 100,
              let badges = row["labels"]?.arrayValue, badges.count <= 100 else { throw ComponentAdapterError.invalid }
        self.closed = closed
        completed = done
        self.pos = pos
        link = "https://trello.com/c/" + short
        updated = date
        members = try ids.map { try TrelloScope.id($0.stringValue) }
        guard Set(members).count == members.count else { throw ComponentAdapterError.invalid }
        labels = try badges.map { badge in
            guard badge["idBoard"] == nil || badge["idBoard"] == .string(board) else { throw ComponentAdapterError.denied }
            let name = badge["name"]?.stringValue ?? ""
            return try TrelloScope.label(name.isEmpty ? badge["color"]?.stringValue : name)
        }.joined(separator:", ")
        if let field = row["due"], field != .null {
            guard let date = field.stringValue.flatMap(TrelloDate.instant) else { throw ComponentAdapterError.invalid }
            due = date
            dueKind = "time"
        } else {
            due = nil
            dueKind = row["due"] == nil ? "hidden" : "none"
        }
        raw = row
    }

    func fields(_ scope: TrelloScope, _ board: TrelloBoard) throws -> [String:CJ] {
        guard let column = board.lists[section] else { throw ComponentAdapterError.conflict }
        var row: [String:CJ] = [
            "id":.string(id),"title":.string(name),"link":.string(link),"updated":.string(updated),
            "state":.string(closed ? "archived" : completed ? "completed" : "open"),
            "dueKind":.string(dueKind),"due":.string(raw["due"]?.stringValue ?? ""),
            "section":.string(section),"sectionName":.string(column)
        ]
        if !scope.widget {
            row["version"] = .string(try scope.version(.array([.string(board.version),raw])))
            row["member"] = .string(members.joined(separator:","))
            row["memberName"] = .string(members.map { board.members[$0] ?? $0 }.joined(separator:","))
            row["mine"] = .bool(members.contains(scope.subject))
            row["completed"] = .bool(completed)
            row["labels"] = .string(labels)
        }
        return row
    }
}
