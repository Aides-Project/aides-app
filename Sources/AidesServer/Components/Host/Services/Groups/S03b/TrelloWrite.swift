import AidesCore
import Foundation

extension TrelloAPI {
    /// One confirmed intent, one POST or PUT, then independent verification.
    /// Trello has no conditional card update. A lost acknowledgement or failed
    /// read-back must reach ServiceHost as uncertain, never as a retry request.
    func write() async throws -> CJ {
        guard scope.writing else { throw ComponentAdapterError.denied }
        let board = try await snapshot()
        if scope.operation == "create" { return try await create(board) }
        let card = try board.selected(scope.text("id"))
        let previous = try card.fields(scope,board)
        guard previous["version"] == scope.input["version"], card.name == scope.text("previous")
        else { throw ComponentAdapterError.conflict }
        var placement: TrelloPlacement?
        var commentID: String?
        var expectedMembers = card.members
        var expectedDue = card.due
        var expectedDone = card.completed
        var expectedDueKind = card.dueKind
        let patch: CJ
        switch scope.operation {
        case "move":
            let preview = try TrelloPlacement(scope,board,card)
            guard preview.fields.allSatisfy({ scope.input[$0.key] == $0.value }) else {
                throw ComponentAdapterError.conflict
            }
            placement = preview
            patch = .object(["idList":.string(scope.text("section")),"pos":preview.position])
        case "complete","reopen":
            expectedDone = scope.operation == "complete"
            guard card.due != nil, card.completed != expectedDone else { throw ComponentAdapterError.conflict }
            patch = .object(["dueComplete":.bool(expectedDone)])
        case "archive": patch = .object(["closed":.bool(true)])
        case "due":
            let due = scope.text("due")
            expectedDue = TrelloDate.instant(due)
            expectedDueKind = due == "clear" ? "none" : "time"
            guard expectedDue != nil || due == "clear" else { throw ComponentAdapterError.invalid }
            guard card.dueKind != "hidden", expectedDue != card.due else { throw ComponentAdapterError.conflict }
            patch = .object(["due":due == "clear" ? .null : .string(due)])
        case "assign":
            let list = scope.text("member")
            expectedMembers = list == "none" ? [] : list.components(separatedBy:",")
            let names = try expectedMembers.map { id in
                guard let name = board.members[id] else { throw ComponentAdapterError.denied }
                return name
            }
            guard (names.isEmpty ? "none" : names.joined(separator:",")) == scope.text("memberName"),
                  Set(expectedMembers) != Set(card.members) else { throw ComponentAdapterError.conflict }
            patch = .object(["idMembers":.array(expectedMembers.map(CJ.string))])
        case "comment":
            patch = .object(["text":.string(scope.text("message"))])
        default: throw ComponentAdapterError.denied
        }
        let path = ["1","cards",card.id]
        if scope.operation == "comment" {
            let response = try await send(.post(patch),path + ["actions","comments"],[])
            commentID = try TrelloScope.id(response["id"]?.stringValue)
        } else {
            let response = try await send(.replace(patch),path,[])
            guard response["id"] == .string(card.id) else { throw ComponentAdapterError.unknown }
        }

        let after = try await snapshot()
        guard after.version == board.version else { throw ComponentAdapterError.unknown }
        let archived = scope.operation == "archive"
        let live: TrelloCard
        if archived {
            // Archived cards disappear from visible. Absence alone is not proof.
            live = try await fetch(card.id)
        } else {
            live = try after.selected(card.id)
        }
        guard live.name == card.name, live.link == card.link, live.closed == archived,
              live.due == expectedDue, live.dueKind == expectedDueKind,
              live.completed == expectedDone, Set(live.members) == Set(expectedMembers)
        else { throw ComponentAdapterError.unknown }
        if let placement { try placement.verify(after,live) }
        else if live.section != card.section { throw ComponentAdapterError.unknown }

        var row = try live.fields(scope,after)
        if let commentID {
            let receipt = try await send(.get,["1","actions",commentID],[
                .init(name:"fields",value:"type,date,data,idMemberCreator"),.init(name:"memberCreator",value:"false")
            ])
            let item = try comment(receipt,card:live)
            guard item["id"] == .string(commentID), receipt["idMemberCreator"] == .string(scope.subject),
                  item["title"] == scope.input["message"] else { throw ComponentAdapterError.unknown }
            row["comment"] = .string(commentID)
            row["link"] = item["link"]
        }
        return after.result(scope,[.object(row)],asOf:now)
    }

    /// Only an acknowledged creation ID or a previously selected, just archived
    /// ID can enter this path. Never look up an unchecked user-supplied card.
    private func fetch(_ id: String) async throws -> TrelloCard {
        let row = try await send(.get,["1","cards",id],[.init(name:"fields",value:Self.fields)])
        let live = try TrelloCard(row,board:scope.board)
        guard live.id == id else { throw ComponentAdapterError.unknown }
        return live
    }

    private func create(_ board: TrelloBoard) async throws -> CJ {
        let section = scope.text("section"), title = scope.text("title")
        guard board.version == scope.text("projectVersion"), board.lists[section] == scope.text("sectionName")
        else { throw ComponentAdapterError.conflict }
        let body: CJ = .object(["name":.string(title),"idList":.string(section)])
        let response = try await send(.post(body),["1","cards"],[])
        let id = try TrelloScope.id(response["id"]?.stringValue)
        guard response["idBoard"] == .string(scope.board), response["idList"] == .string(section)
        else { throw ComponentAdapterError.unknown }
        let after = try await snapshot()
        guard board.version == after.version else { throw ComponentAdapterError.unknown }
        let live = try await fetch(id)
        guard live.section == section, live.name == title, !live.closed else { throw ComponentAdapterError.unknown }
        return after.result(scope,[.object(try live.fields(scope,after))],asOf:now)
    }
}
