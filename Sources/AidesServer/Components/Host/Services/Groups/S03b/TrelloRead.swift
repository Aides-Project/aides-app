import AidesCore
import Foundation

struct TrelloAPI: Sendable {
    let scope: TrelloScope
    let now: Date
    let send: @Sendable (ServiceCommand,[String],[URLQueryItem]) async throws -> CJ

    static let fields = "idBoard,idList,name,closed,due,dueComplete,idMembers,labels,dateLastActivity,pos,shortLink"
    func snapshot() async throws -> TrelloBoard {
        let me = try await send(.get,["1","members","me"],[.init(name:"fields",value:"id")])
        guard me["id"] == .string(scope.subject) else { throw ComponentAdapterError.denied }
        let include = !["members","sections","create"].contains(scope.operation)
        var query: [URLQueryItem] = [
            .init(name:"fields",value:"name,closed,idOrganization,prefs"),
            .init(name:"memberships",value:"all"),.init(name:"members",value:"all"),
            .init(name:"member_fields",value:"fullName"),
            .init(name:"lists",value:"open"),.init(name:"list_fields",value:"name,idBoard,closed")
        ]
        if include {
            query.append(.init(name:"cards",value:"visible"))
            query.append(.init(name:"card_fields",value:Self.fields))
        }
        let board = try await send(.get,["1","boards",scope.board],query)
        return try TrelloBoard(board,scope:scope,includeCards:include)
    }

    func read() async throws -> CJ {
        guard !scope.writing else { throw ComponentAdapterError.denied }
        let board = try await snapshot()
        switch scope.operation {
        case "members","sections":
            let listing = scope.operation == "sections"
            let names = listing ? board.lists : board.members
            let ids = listing ? board.sections : names.keys.sorted()
            let items = try ids.prefix(500).map { key -> CJ in
                guard let name = names[key] else { throw ComponentAdapterError.invalid }
                return .object(["id":.string(key),"title":.string(name)])
            }
            return board.result(scope,items,asOf:now,truncated:ids.count > items.count)
        case "cards": return try browse(board)
        case "detail","comments","placement":
            let card = try board.selected(scope.text("id"))
            if scope.operation == "comments" {
                let rows = try await comments(card)
                return board.result(scope,rows,asOf:now,truncated:rows.count == 25)
            }
            var row = try card.fields(scope,board)
            if scope.operation == "detail" {
                row["checklist"] = .string(try await checklist(card))
            } else {
                let preview = try TrelloPlacement(scope,board,card)
                row.merge(preview.fields) { _, next in next }
            }
            return board.result(scope,[.object(row)],asOf:now)
        default: throw ComponentAdapterError.denied
        }
    }

    private func browse(_ board: TrelloBoard) throws -> CJ {
        let zone = scope.text("zone"), period = scope.widget ? "upcoming" : scope.input["period"]?.stringValue ?? "all"
        let member = scope.text("member"), section = scope.text("section"), page = scope.text("page")
        guard ["all","mine","upcoming"].contains(period),
              section.isEmpty || board.lists[section] != nil, member.isEmpty || board.members[member] != nil,
              zone.utf8.count <= 64, let tz = TimeZone(identifier:zone.isEmpty ? "UTC" : zone),
              let number = Int(page.isEmpty ? "1" : page), (1...40).contains(number),
              page.isEmpty || page == String(number), !scope.widget || number == 1
        else { throw ComponentAdapterError.invalid }
        var through = scope.text("through")
        if !through.isEmpty && !TrelloDate.valid(through) { throw ComponentAdapterError.invalid }
        if period == "upcoming" && through.isEmpty {
            var calendar = Calendar(identifier:.gregorian)
            calendar.timeZone = tz
            guard let limit = calendar.date(byAdding:.day,value:7,to:now) else { throw ComponentAdapterError.invalid }
            through = TrelloDate.day(limit,zone:tz)
        }
        var cards = board.cards.filter { card in
            if !member.isEmpty && !card.members.contains(member) { return false }
            if !section.isEmpty && card.section != section { return false }
            if period == "mine" && !card.members.contains(scope.subject) { return false }
            if period != "all" && card.completed { return false }
            if !through.isEmpty {
                guard let date = card.due else { return false }
                return TrelloDate.day(date,zone:tz) <= through
            }
            return true
        }
        if period == "upcoming" {
            cards.sort { ($0.due ?? .distantFuture, $0.id) < ($1.due ?? .distantFuture, $1.id) }
        }
        let offset = (number - 1) * 25, size = scope.widget ? 6 : 25
        let rows = try cards.dropFirst(offset).prefix(size).map { CJ.object(try $0.fields(scope,board)) }
        let more = cards.count > offset + rows.count
        return board.result(scope,rows,asOf:now,next:more && !scope.widget ? number + 1 : nil,truncated:more)
    }

    private func checklist(_ card: TrelloCard) async throws -> String {
        let value = try await send(.get,["1","cards",card.id,"checklists"],[
            .init(name:"fields",value:"idCard,idBoard,name"),.init(name:"checkItems",value:"all"),
            .init(name:"checkItem_fields",value:"name,state")
        ])
        guard let checks = value.arrayValue, checks.count <= 100 else { throw ComponentAdapterError.invalid }
        var text = ""
        for check in checks {
            guard check["idCard"] == .string(card.id), check["idBoard"] == .string(scope.board),
                  let items = check["checkItems"]?.arrayValue else { throw ComponentAdapterError.denied }
            let id = try TrelloScope.id(check["id"]?.stringValue)
            text += try TrelloScope.label(check["name"]?.stringValue) + "\n"
            for item in items {
                guard item["idChecklist"] == nil || item["idChecklist"] == .string(id),
                      let state = item["state"]?.stringValue, ["complete","incomplete"].contains(state)
                else { throw ComponentAdapterError.invalid }
                let name = try TrelloScope.label(item["name"]?.stringValue,max:2048)
                text += (state == "complete" ? "☑ " : "☐ ") + name + "\n"
                guard text.utf8.count <= 16384 else { throw ComponentAdapterError.limit }
            }
        }
        guard text.utf8.count <= 16384 else { throw ComponentAdapterError.limit }
        return text.trimmingCharacters(in:.newlines)
    }

    func comments(_ card: TrelloCard) async throws -> [CJ] {
        let data = try await send(.get,["1","cards",card.id,"actions"],[
            .init(name:"filter",value:"commentCard"),.init(name:"limit",value:"25"),
            .init(name:"fields",value:"type,date,data,idMemberCreator"),.init(name:"memberCreator",value:"false")
        ])
        guard let rows = data.arrayValue, rows.count <= 25 else { throw ComponentAdapterError.invalid }
        return try rows.map { try comment($0,card:card) }
    }

    func comment(_ row: CJ, card: TrelloCard) throws -> CJ {
        let id = try TrelloScope.id(row["id"]?.stringValue)
        guard row["type"] == .string("commentCard"), row["data"]?["card"]?["id"] == .string(card.id),
              row["data"]?["board"]?["id"] == .string(scope.board),
              let date = row["date"]?.stringValue, TrelloDate.instant(date) != nil,
              let text = row["data"]?["text"]?.stringValue, !text.isEmpty, text.utf8.count <= 16384
        else { throw ComponentAdapterError.denied }
        return .object(["id":.string(id),"title":.string(text),"updated":.string(date),
                        "link":.string(card.link + "#comment-" + id)])
    }
}
