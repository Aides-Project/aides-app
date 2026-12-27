import AidesCore
import SwiftUI

/// Only a random per-render token enters the pasteboard. A token cannot select
/// a card in another view, on another board, or after the board is reloaded.
struct ProjectTrelloDrag {
    private var cards: [String:String] = [:]
    init(_ board: ProjectTrelloSnapshot) {
        for row in board.cards { cards[row.fieldID] = UUID().uuidString }
    }
    func token(for id: String) -> String? { cards[id] }
    func resolve(_ tokens: [String]) -> String? {
        guard tokens.count == 1 else { return nil }
        return cards.first(where: { $0.value == tokens.first })?.key
    }
}

struct ProjectTrelloColumns: View {
    let board: ProjectTrelloSnapshot
    let chinese: Bool
    let writable: Bool
    let details: Bool
    let detail: (String) -> Void
    let place: (ComponentJSON) -> Void
    @ViewState private var selection: String?
    @ViewState private var drag: ProjectTrelloDrag?
    @ViewState private var target: String?
    @Environment(\.desktopPalette) private var palette
    @Environment(\.isEnabled) private var enabled
    private func text(_ english: String, _ zh: String) -> String { chinese ? zh : english }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(verbatim:board.page.text("project")).desktopUIFont(.headline)
            if writable {
                Text(text("Drag a card onto a position, or select a card and choose a position to preview. Only cards on this page are shown. The preview checks the full list.",
                      "拖动卡片到目标位置，或选中卡片再选择位置，即可预览。这里只显示本页卡片，预览时会核对完整列表。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            } else {
                Text(text("Read only. Check permission to preview and move cards.",
                          "当前只读。请检查预览位置与移动卡片的权限。")).foregroundStyle(DesktopSecondary())
            }
            ScrollView(.horizontal) {
                // Use the tallest list, including lists initially outside the
                // viewport. There are at most 25 cards on the current page.
                HStack(alignment:.top,spacing:12) {
                    ForEach(board.lists,id:\.fieldID) { list in
                        VStack(alignment:.leading,spacing:8) {
                            Text(verbatim:list.text("title")).desktopUIFont(.headline)
                            if board.lists.contains(where: { $0.fieldID != list.fieldID && $0["title"] == list["title"] }) {
                                Text(verbatim:list.fieldID).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                            }
                            if writable { gap(list,after:nil) }
                            ForEach(board.cards.filter { $0.text("section") == list.fieldID },id:\.fieldID) { item in
                                if writable, let token = drag?.token(for:item.fieldID) {
                                    card(item).draggable(token) {
                                        Label(text("Move card","移动卡片"),systemImage:"rectangle.on.rectangle")
                                            .padding(8).background(.regularMaterial,in:.rect(cornerRadius:8))
                                    }
                                } else { card(item) }
                                if writable { gap(list,after:item) }
                            }
                        }
                        .padding(12).frame(width:270,alignment:.leading)
                        .background(.quaternary,in:.rect(cornerRadius:12))
                    }
                }
            }
        }
        .buttonStyle(.desktopFlat)
        .onAppear { drag = ProjectTrelloDrag(board) }
        .onDisappear { drag = nil; selection = nil; target = nil }
    }

    private func card(_ item: ComponentJSON) -> some View {
        let chosen = selection == item.fieldID
        let due = switch item.text("dueKind") {
        case "time": item.text("due")
        case "none": text("No due date","未设置期限")
        default: text("Due date unavailable","无权查看期限")
        }
        return VStack(alignment:.leading,spacing:6) {
            if writable {
                Button { selection = chosen ? nil : item.fieldID } label: {
                    Label(item.text("title"),systemImage:chosen ? "checkmark.circle.fill" : "circle")
                        .multilineTextAlignment(.leading).fixedSize(horizontal:false,vertical:true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(text("Select card ","选择卡片 ") + item.text("title"))
                .accessibilityValue(item.fieldID)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            } else { Text(verbatim:item.text("title")).desktopUIFont(.headline) }
            if chosen || board.cards.contains(where: { $0.fieldID != item.fieldID && $0["title"] == item["title"] }) {
                Text(verbatim:item.fieldID).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            if !item.text("labels").isEmpty { Label(item.text("labels"),systemImage:"tag") }
            if !item.text("memberName").isEmpty { Label(item.text("memberName"),systemImage:"person.2") }
            Label(due,systemImage:"calendar")
            Text(item.flag("completed") ? text("Due date completed","期限已标为完成") : text("Open","进行中"))
            if details {
                Button(text("View checklist","查看检查项")) { detail(item.fieldID) }
                    .accessibilityLabel(text("Checklist for ","查看检查项 ") + item.text("title"))
            }
        }
        .desktopUIFont(.callout).frame(maxWidth:.infinity,alignment:.leading).padding(10)
        .background(.background,in:.rect(cornerRadius:8))
        .overlay {
            if chosen {
                RoundedRectangle(cornerRadius:8)
                    .strokeBorder(palette.focus,lineWidth:palette.increased ? 3 : 2)
                    .allowsHitTesting(false)
            }
        }
    }

    private func gap(_ list: ComponentJSON, after item: ComponentJSON?) -> some View {
        let after = item?.fieldID ?? "top"
        let key = list.fieldID + "." + after
        let label = item == nil ? text("Top of list","列表顶部") : text("After this card","放在此卡片后")
        let title = item.map { text("After ","放在此卡片后 ") + $0.text("title") + " (" + $0.fieldID + ")" } ?? label
        // The drop destination remains active before keyboard selection.
        return ZStack {
            Button {
                if let selection { _ = choose(selection,list:list.fieldID,after:after) }
            } label: {
                Label(label,systemImage:"arrow.right.to.line").frame(maxWidth:.infinity,minHeight:26)
            }
            .disabled(selection == nil || selection == after)
            .accessibilityLabel(title)
            .accessibilityValue(list.text("title") + " (" + list.fieldID + ")")
        }
        .padding(3)
        .background(target == key ? palette.selection.background : .clear,in:.rect(cornerRadius:6))
        .overlay {
            if target == key {
                RoundedRectangle(cornerRadius:6)
                    .strokeBorder(palette.focus,lineWidth:palette.increased ? 3 : 2)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(.rect)
        .dropDestination(for:String.self) { tokens,_ in
            guard let card = drag?.resolve(tokens) else { return false }
            return choose(card,list:list.fieldID,after:after)
        } isTargeted: { active in
            if active { target = key } else if target == key { target = nil }
        }
    }

    private func choose(_ id: String, list: String, after: String) -> Bool {
        guard enabled, let input = board.placement(id,section:list,after:after) else { return false }
        drag = nil
        place(input)
        return true
    }
}
