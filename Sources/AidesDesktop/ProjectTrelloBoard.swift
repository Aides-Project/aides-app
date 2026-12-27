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
    private var chinese: Bool { page.copy.languages.first == "zh-Hans" }
    private func text(_ english: String, _ zh: String) -> String { chinese ? zh : english }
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
                        Label(text("Open board","打开看板"),systemImage:"rectangle.split.3x1")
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
                Text(verbatim:row.text("checklist").isEmpty ? text("No checklist items","没有检查项") : row.text("checklist"))
                columns(board)
            } else { stale }
        case "placement":
            if writable, let input = board.move(request:request.input,preview:result) {
                if cancelled { columns(board) }
                else { preview(board,input:input) }
            } else { stale }
        case "move":
            if board.verified(request.input,result:result) {
                Label(text("Trello verified the card and its position.","Trello 已回读卡片并核实位置。"),
                      systemImage:"checkmark.circle")
                position(board,request.input)
            } else {
                Text(text("Move unconfirmed. Check Activity and the board before trying again.",
                          "移动结果未知。请先核对活动记录与看板，再决定是否重新操作。"))
            }
            reloadButton
        default: EmptyView()
        }
    }

    private var reloadButton: some View {
        Button(text("Read cards again","重新读取卡片"),action:reload)
    }

    private var stale: some View {
        VStack(alignment:.leading) {
            Text(text("The board, card or list is no longer current. Read the board again.",
                      "看板、卡片或列表已失效，请重新读取。")).foregroundStyle(DesktopSecondary())
            reloadButton
        }
    }

    private func columns(_ board: ProjectTrelloSnapshot) -> some View {
        ProjectTrelloColumns(board:board,chinese:chinese,writable:writable,details:permits("detail",["id"])) { card in
            send(board,"detail",.object(["resource":.string(board.resource),"id":.string(card)]))
        } place: { input in send(board,"placement",input) }
    }

    private func position(_ board: ProjectTrelloSnapshot, _ input: ComponentJSON) -> some View {
        let visibility = switch board.page.text("visibility") {
        case "public": text("Public","公开")
        case "org": text("Workspace","工作区可见")
        case "enterprise": text("Enterprise","企业可见")
        default: text("Private","私密")
        }
        let old = board.cards.first { $0.fieldID == input.fieldID }
        let after = input.text("after") == "top" ? text("Top of list","列表顶部") : input.text("afterName")
        let before = input.text("before") == "bottom" ? text("End of list","列表末尾") : input.text("beforeName")
        return VStack(alignment:.leading,spacing:6) {
            NativePanelFact(text("Trello board","Trello 看板"), board.page.text("project"))
            NativePanelFact(text("Visibility","可见范围"), visibility)
            if let account { NativePanelFact(text("Account","账号"), client.accountLabel(account)) }
            NativePanelFact(text("List","列表"), (old?.text("sectionName") ?? "") + " → " + input.text("sectionName"))
            Label(after,systemImage:"arrow.up").foregroundStyle(DesktopSecondary())
            Text(verbatim:input.text("previous")).desktopUIFont(.body,weight:.semibold)
            Label(before,systemImage:"arrow.down").foregroundStyle(DesktopSecondary())
            DisclosureGroup(text("Check board and card IDs","核对看板和卡片 ID")) {
                NativePanelFact(text("Board","看板"), board.resource)
                NativePanelFact(text("List","列表"), input.text("section"))
                if input.text("after") != "top" { NativePanelFact(text("Above","上方卡片"), input.text("after")) }
                NativePanelFact(text("Card","移动卡片"), input.fieldID)
                if input.text("before") != "bottom" { NativePanelFact(text("Below","下方卡片"), input.text("before")) }
            }.textSelection(.enabled)
        }.fixedSize(horizontal:false,vertical:true)
    }

    private func preview(_ board: ProjectTrelloSnapshot, input: ComponentJSON) -> some View {
        VStack(alignment:.leading,spacing:10) {
            Text(text("Review this move","预览移动位置")).desktopUIFont(.title3,weight:.semibold)
            position(board,input)
            Text(text("Board members and watchers may be notified. Trello cannot lock this position against simultaneous edits. Check the result before retrying.",
                      "看板成员及关注者可能收到通知。Trello 无法锁定位置来阻止并发修改，请先核对结果再重试。"))
                .fixedSize(horizontal:false,vertical:true)
            NativePanelActions {
                Button(text("Cancel","取消")) { cancelled = true }
                Button(text("Confirm and request move","确认并提交移动申请")) { send(board,"move",input) }
                    .buttonStyle(.desktopFlatProminent).accessibilityIdentifier("trello-confirm-move")
            }
        }.padding(12).background(.quaternary,in:.rect(cornerRadius:10))
    }
}
