import AidesCore
import SwiftUI

/// An Area grant is a single explicit selector. The account projection does
/// not expose the private subject. The host checks workspace identity on use.
struct NotionTarget: Equatable {
    enum Kind: String { case page, source }
    var kind: Kind = .page
    var workspace = ""
    var database = ""
    var item = ""

    init() {}

    init?(resources: [String]) {
        guard resources.count == 1 else { return nil }
        let parts = resources[0].components(separatedBy: "/")
        guard parts.count == 3 || parts.count == 4, let kind = Kind(rawValue: parts[1]),
              (kind == .page ? 3 : 4) == parts.count else { return nil }
        self.kind = kind
        workspace = parts[0]
        if kind == .source { database = parts[2] }
        item = parts[parts.count - 1]
        guard selector == resources[0] else { return nil }
    }

    var selector: String? {
        guard NotionConnection.validID(workspace), NotionConnection.validID(item) else { return nil }
        switch kind {
        case .page: return workspace + "/page/" + item
        case .source:
            guard NotionConnection.validID(database) else { return nil }
            return workspace + "/source/" + database + "/" + item
        }
    }

    var label: String {
        kind == .page ? L10n.text("Notion page") : L10n.text("Notion data source")
    }

    mutating func select(_ next: Kind) {
        guard next != kind else { return }
        kind = next
        database = ""
        item = ""
    }

    mutating func edit(_ key: WritableKeyPath<Self, String>, _ text: String) {
        guard self[keyPath: key] != text else { return }
        if key == \.workspace { database = "" }
        if key != \.item { item = "" }
        self[keyPath: key] = text
    }

    static func permissionLabel(_ operation: ComponentJSON) -> String {
        let title: String = switch operation.fieldID {
        case "page": L10n.text("Read page details")
        case "blocks": L10n.text("Read page blocks")
        case "schema": L10n.text("Read data source properties")
        case "query": L10n.text("Query records")
        case "createpage": L10n.text("Create a child page")
        case "createrecord": L10n.text("Create a record")
        case "append": L10n.text("Append a paragraph or to-do")
        case "editblock": L10n.text("Edit one text block")
        case "editproperty": L10n.text("Edit one record property")
        default: operation.fieldName
        }
        return operation.updating("name", .string(title)).permissionLabel
    }

    func permits(_ op: ComponentJSON, scopes: [String]) -> Bool {
        guard selector != nil, NotionConnection.allows(scopes), op.text("connection") == NotionConnection.declaration,
              let exec = op["execution"], exec.text("adapter") == "host", exec["version"]?.intValue == 1,
              exec.text("capability") == "service", exec["profile"]?.fieldID == NotionConnection.declaration
        else { return false }
        let callers: Set<String> = op.fieldID == "query" ? ["agent", "view", "widget"] : ["agent", "view"]
        let action = exec.text("action")
        guard !op.strings("availability").isEmpty, Set(op.strings("availability")).isSubset(of: callers),
              Set(op.strings("effects")) == [action, "outbound"] else { return false }
        switch (kind, action, op.fieldID) {
        case (.page, "read", "page"), (.page, "read", "blocks"),
             (.source, "read", "schema"), (.source, "read", "query"): return true
        case (.page, "create", "createpage"), (.page, "update", "append"),
             (.source, "create", "createrecord"): return scopes.contains("content.insert")
        case (.page, "update", "editblock"), (.source, "update", "editproperty"): return scopes.contains("content.update")
        default: return false
        }
    }
}

extension BindingDraft {
    mutating func selectNotionAccount(_ id: String) {
        guard value.text("connection") != id else { return }
        value = value.updating("connection", id.isEmpty ? nil : .string(id))
        selectNotionTarget(NotionTarget())
    }

    mutating func selectNotionTarget(_ target: NotionTarget) {
        let resources = target.selector.map { [ComponentJSON.string($0)] } ?? []
        value = value.updating("resources", .array(resources))
            .updating("operations", .array([])).updating("eligible", .bool(false))
    }

    func notionOperations(_ operations: [ComponentJSON], account: ComponentJSON?) -> Set<String> {
        guard let account, NotionConnection.matches(account), account.fieldID == value.text("connection"),
              account["installation"] == value["installation"], account["entry"] == value["entry"],
              let target = NotionTarget(resources: value.strings("resources")) else { return [] }
        return Set(operations.filter { target.permits($0, scopes: account.strings("scopes")) }.map(\.fieldID))
    }
}

struct ComponentNotionResources: View {
    @Binding var draft: BindingDraft
    @ViewState private var target: NotionTarget

    init(draft: Binding<BindingDraft>) {
        _draft = draft
        _target = ViewState(initialValue: NotionTarget(resources: draft.wrappedValue.value.strings("resources")) ?? NotionTarget())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DesktopPicker(L10n.text("Notion resource"), selection: Binding(get: { target.kind }, set: { next in
                guard next != target.kind else { return }
                target.select(next)
                draft.selectNotionTarget(target)
            }), options: [
                .init(.page, L10n.text("Notion page")),
                .init(.source, L10n.text("Notion data source"))
            ])
            Text(target.kind == .page ?
                L10n.text("Only this page and its blocks. Parent and child pages are excluded.") :
                L10n.text("Only this data source and its records. Choose Query records to use the widget."))
                .desktopUIFont(.callout)
        }
        field(\.workspace, L10n.text("Notion workspace ID"))
        if target.kind == .source { field(\.database, L10n.text("Notion database ID")) }
        VStack(alignment: .leading, spacing: 6) {
            field(\.item, target.kind == .page ? L10n.text("Notion page ID") : L10n.text("Notion data source ID"))
            if let selector = target.selector {
                DisclosureGroup(ccText("Full resource ID","完整资源 ID")) {
                    Text(verbatim: selector).textSelection(.enabled).desktopUIFont(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(L10n.text("Re-enter the workspace ID used for this connection and one target. Use lowercase UUIDs with hyphens."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                ForEach(draft.value.strings("resources"), id: \.self) { prior in
                    Text(verbatim: prior).textSelection(.enabled).desktopUIFont(.caption)
                }
            }
            Text(L10n.text("Changing the account or resource clears operation and cloud approval choices."))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
    }

    private func field(_ key: WritableKeyPath<NotionTarget, String>, _ label: String) -> some View {
        let input = Binding<String>(get: { target[keyPath: key] }, set: { next in
            guard target[keyPath: key] != next else { return }
            target.edit(key, next)
            draft.selectNotionTarget(target)
        })
        return VStack(alignment: .leading, spacing: 4) {
            DesktopEditableField(label, text: input, onRevert: { [old = draft, previous = target] in
                if draft.revertResourceEdit(to: old) { target = previous }
            })
            if !input.wrappedValue.isEmpty && !NotionConnection.validID(input.wrappedValue) {
                Text(ccText("Use a lowercase UUID with hyphens.", "请使用带连字符的小写 UUID。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
            }
        }
    }
}
