import AidesCore
import SwiftUI

/// A snapshot stays in this view only while a board-initiated follow-up is
/// in progress. The generic page owns authorization, approval and delivery.
struct ProjectTrelloBoard: View {
    let client: ComponentClient
    let binding: ComponentJSON
    let page: ComponentPage
    let form: ComponentActionForm
    let working: Bool
    let perform: (String, ComponentJSON) -> Void
    let reload: () -> Void

    private struct Request {
        let board: ProjectTrelloSnapshot
        let action: String
        let input: ComponentJSON
    }
    @ViewState private var pending: Request?
    @ViewState private var cancelled = false
    private var language: AppLanguage { page.copy.controlLanguage }
    private var resource: String { form.fields.text("resource") }

    private func permits(_ name: String, _ keys: Set<String>) -> Bool {
        guard page.editor == nil, page.sources.isEmpty, let action = page.action(name), let node = page.resultNode(for:name),
              let op = client.nativeHostOperation(action,page:binding), op.strings("resources") == ["board"],
              node["itemsKey"] == nil || node.text("itemsKey") == "items",
              ProjectNativeAction.matches(action,keys:keys.union(["resource"])) else { return false }
        return client.projectGrant(action,binding:binding,resource:resource)
    }

    private var account: ComponentJSON? {
        guard let source = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              let user = client.connections.first(where: { $0["id"] == source["connection"] }),
              user.text("method") == "token", user.text("declaration") == "trello",
              user.text("origin") == "https://api.trello.com", user.strings("scopes").contains("read"),
              client.accountStatus(user.fieldID) == .active else { return nil }
        return user
    }

    private var writable: Bool {
        account?.strings("scopes").contains("write") == true &&
        permits("placement",["id","section","after"]) &&
        permits("move",["id","version","previous","section","sectionName","after","afterName","before","beforeName","positionVersion"])
    }

    private var current: Request? {
        guard let pending, pending.board.fields == form.fields, pending.input == form.submittedRow,
              pending.action == form.actionID else { return nil }
        return pending
    }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            if let result = form.result, form.submittedFields == form.fields,
               permits("cards",["period","through","zone","member","page","section"]),
               permits("sections",[]), account != nil {
                if form.actionID == "cards", let board = ProjectTrelloSnapshot(fields:form.fields,cards:result) {
                    Button {
                        send(board,"sections",.object(["resource":.string(board.resource)]))
                    } label: {
                        Label(L10n.text("Open board", id: "component.trello.openBoard", language: language),systemImage:"rectangle.split.3x1")
                    }
                    .accessibilityIdentifier("trello-open-board")
                } else if let current {
                    followUp(current,result:result)
                }
            }
        }
        .buttonStyle(.desktopFlat)
        .disabled(working)
        .privacySensitive()
        .onChange(of:form.fields) { pending = nil }
        .onChange(of:working) {
            if !working && (form.result == nil || current == nil) { pending = nil }
        }
        .onDisappear { pending = nil }
    }

    private func send(_ board: ProjectTrelloSnapshot, _ action: String, _ input: ComponentJSON) {
        guard !working, board.fields == form.fields, form.result != nil else { return }
        cancelled = false
        pending = Request(board:board,action:action,input:input)
        perform(action,input)
    }

    @ViewBuilder private func followUp(_ request: Request, result: ComponentJSON) -> some View {
        let board = request.board
        switch request.action {
        case "sections":
            if let loaded = ProjectTrelloSnapshot(fields:board.fields,cards:board.page,sections:result) {
                columns(loaded)
            } else { stale }
        case "detail":
            if permits("detail",["id"]), board.matches(result), result.items("items").count == 1,
               let row = result.items("items").first, row.fieldID == request.input.fieldID,
               board.cards.contains(where: { $0.fieldID == row.fieldID && $0["version"] == row["version"] }) {
                Text(verbatim:row.text("title")).desktopUIFont(.headline)
                Text(verbatim:row.text("checklist").isEmpty ? L10n.text("No checklist items", language: language) : row.text("checklist"))
                columns(board)
            } else { stale }
        case "placement":
            if writable, let input = board.move(request:request.input,preview:result) {
                if cancelled { columns(board) }
                else { preview(board,input:input) }
            } else { stale }
        case "move":
            if board.verified(request.input,result:result) {
                Label(L10n.text("Trello verified the card and its position.", language: language),
                      systemImage:"checkmark.circle")
                position(board,request.input)
            } else {
                Text(L10n.text("Move unconfirmed. Check Activity and the board before trying again.", language: language))
            }
            reloadButton
        default: EmptyView()
        }
    }

    private var reloadButton: some View {
        Button(L10n.text("Read cards again", language: language),action:reload)
    }

    private var stale: some View {
        VStack(alignment:.leading) {
            Text(L10n.text("The board, card or list is no longer current. Read the board again.", language: language))
                .foregroundStyle(DesktopSecondary())
            reloadButton
        }
    }

    private func columns(_ board: ProjectTrelloSnapshot) -> some View {
        ProjectTrelloColumns(board:board,language:language,writable:writable,details:permits("detail",["id"])) { card in
            send(board,"detail",.object(["resource":.string(board.resource),"id":.string(card)]))
        } place: { input in send(board,"placement",input) }
    }

    private func position(_ board: ProjectTrelloSnapshot, _ input: ComponentJSON) -> some View {
        let visibility = switch board.page.text("visibility") {
        case "public": L10n.text("Public", id: "component.forms.publicVisibility", language: language)
        case "org": L10n.text("Workspace", id: "component.trello.workspaceVisibility", language: language)
        case "enterprise": L10n.text("Enterprise", id: "component.trello.enterpriseVisibility", language: language)
        default: L10n.text("Private", id: "component.forms.privateVisibility", language: language)
        }
        let old = board.cards.first { $0.fieldID == input.fieldID }
        let after = input.text("after") == "top" ? L10n.text("Top of list", language: language) : input.text("afterName")
        let before = input.text("before") == "bottom" ? L10n.text("End of list", language: language) : input.text("beforeName")
        return VStack(alignment:.leading,spacing:6) {
            NativePanelFact(L10n.text("Trello board", language: language), board.page.text("project"))
            NativePanelFact(L10n.text("Visibility", id: "component.forms.visibility", language: language), visibility)
            if let account { NativePanelFact(L10n.text("Account",
                id: "component.forms.account", language: language), client.accountLabel(account)) }
            NativePanelFact(L10n.text("List",
                id: "component.trello.list", language: language), (old?.text("sectionName") ?? "") + " → " + input.text("sectionName"))
            Label(after,systemImage:"arrow.up").foregroundStyle(DesktopSecondary())
            Text(verbatim:input.text("previous")).desktopUIFont(.body,weight:.semibold)
            Label(before,systemImage:"arrow.down").foregroundStyle(DesktopSecondary())
            DisclosureGroup(L10n.text("Check board and card IDs", language: language)) {
                NativePanelFact(L10n.text("Board", id: "component.trello.board", language: language), board.resource)
                NativePanelFact(L10n.text("List", id: "component.trello.list", language: language), input.text("section"))
                if input.text("after") != "top" { NativePanelFact(L10n.text("Above",
                    id: "component.trello.cardAbove", language: language), input.text("after")) }
                NativePanelFact(L10n.text("Card", id: "component.trello.movedCard", language: language), input.fieldID)
                if input.text("before") != "bottom" { NativePanelFact(L10n.text("Below",
                    id: "component.trello.cardBelow", language: language), input.text("before")) }
            }.textSelection(.enabled)
        }.fixedSize(horizontal:false,vertical:true)
    }

    private func preview(_ board: ProjectTrelloSnapshot, input: ComponentJSON) -> some View {
        VStack(alignment:.leading,spacing:10) {
            Text(L10n.text("Review this move", language: language)).desktopUIFont(.title3,weight:.semibold)
            position(board,input)
            Text(L10n.text("Board members and watchers may be notified. Trello cannot lock this position against simultaneous edits. Check the result before retrying.", language: language))
                .fixedSize(horizontal:false,vertical:true)
            NativePanelActions {
                Button(L10n.text("Cancel", language: language)) { cancelled = true }
                Button(L10n.text("Confirm and request move", language: language)) { send(board,"move",input) }
                    .buttonStyle(.desktopFlatProminent).accessibilityIdentifier("trello-confirm-move")
            }
        }.padding(12).background(.quaternary,in:.rect(cornerRadius:10))
    }
}
