import AidesCore
import SwiftUI

/// The full binding remains the routing key. A suffix only resolves
/// collisions the workspace account aliases did not already resolve.
enum MailAccountCaption {
    static func labels(_ rows: [(label: String, id: String)]) -> [String] {
        let byName = Dictionary(grouping: rows) { $0.label.lowercased() }
        return rows.map { row in
            guard let matches = byName[row.label.lowercased()], matches.count > 1 else { return row.label }
            let prefix = row.id.prefix(8)
            let collision = matches.contains { $0.id != row.id && $0.id.prefix(8) == prefix }
            return row.label + " (" + (collision ? row.id : String(prefix)) + ")"
        }
    }
}

/// Discovery uses only host catalog data. A group never holds results, form
/// fields or approvals. Those belong to the individual, versioned panels.
struct InboxAccount: Identifiable {
    let binding: ComponentJSON
    let account: String
    let label: String
    let operations: Set<String>
    var id: String { binding.fieldID }

    static let filters = ["folder", "sender", "after", "before", "keyword", "unread"]
    static func accepts(_ page: ComponentPage) -> Bool {
        let query = Dictionary(uniqueKeysWithValues: (filters + ["cursor"]).map { ($0, ComponentJSON.string("$state." + $0)) })
        return page.content["presentationVersion"]?.intValue == 4 &&
            page.sources.contains { $0.fieldID == "folders" } &&
            page.sources.contains { $0.fieldID == "inbox" } &&
            page.sources.filter { ["inbox","folders"].contains($0.fieldID) }.allSatisfy {
                $0.fieldID == $0.text("operation") &&
                (($0.fieldID == "folders" && $0["input"] == .object([:])) ||
                 ($0.fieldID == "inbox" && $0["input"] == .object(query)))
            } && page.controls.contains {
                $0.text("type") == "list" && $0.text("source") == "inbox" &&
                    $0.strings("fields").contains("account") && $0["reference"] == nil
            }
    }

    /// Use the host account alias in visible rows, including conversation
    /// results. Never consult a provider's display text to route an action.
    func labeled(_ value: ComponentJSON?) -> ComponentJSON? {
        guard let items = value?["items"]?.arrayValue else { return value }
        return value?.updating("items", .array(items.map { $0.updating("account", .string(label)) }))
    }
}

extension ComponentClient {
    /// Draft-only accounts need not grant listing. Keep such a page separate
    /// from grouped inboxes and do not attempt reads outside its own scopes.
    func standaloneWriter(_ page: ComponentPage, binding: ComponentJSON) -> InboxAccount? {
        let smtp = ComponentMailProfile(rawValue:binding.text("entry"))?.sending == true &&
            mailOperation("identities",action:"read",view:binding) != nil
        guard page.editor != nil, InboxAccount.accepts(page) || smtp,
              !pagePresentation(binding).needsReview,
              let connector = bindings.first(where: { $0["id"] == binding["connector"] }),
              let account = connections.first(where: { $0["id"] == connector["connection"] }),
              connector["entry"] == binding["entry"], account["entry"] == connector["entry"] else { return nil }
        var operations = InboxAccount.authorized(Set(connector.strings("operations")),scopes:account.strings("scopes"))
        if smtp {
            guard ComponentMailProfile.account(account)?.sending == true else { return nil }
            if !operations.contains("draft") { operations.remove("send") }
            if !connector.strings("resources").contains("attachments") {
                operations.subtract(["attach","filelist","fileinspect"])
            }
        }
        return InboxAccount(binding:binding, account:account.fieldID, label:accountLabel(account), operations:operations)
    }

    func inboxAccounts(for current: ComponentJSON) -> [InboxAccount] {
        guard areaEnabled, project == nil, current.text("kind") == "view",
              let package = installations.first(where: { $0.fieldID == current.text("installation") }),
              !package.flag("invalid"), !package.flag("incompatible"), isMember(package) else { return [] }
        let views = package["manifest"]?.items("views") ?? []
        func account(_ view: ComponentJSON) -> InboxAccount? {
            guard view["installation"] == current["installation"], view["version"]?.intValue != nil,
                  package["presentations"]?["view." + view.text("entry")] == .number(4),
                  let connector = bindings.first(where: { $0["id"] == view["connector"] }),
                  view["entry"] == connector["entry"],
                  let entry = views.first(where: { $0.fieldID == view.text("entry") }),
                  entry.strings("requires") == ["connector:" + connector.text("entry")],
                  let account = connections.first(where: { $0["id"] == connector["connection"] }),
                  account.strings("scopes").contains("mail.list"),
                  let inbox = nativeHostOperation(.object(["operation":.string("inbox")]), page:view),
                  inbox["execution"]?["capability"] == .string("service"),
                  inbox["execution"]?["action"] == .string("read"),
                  inbox["execution"]?["profile"]?["id"] == account["declaration"],
                  !account.text("declaration").isEmpty, inbox["connection"] == account["declaration"],
                  let folders = package["connectors"]?[connector.text("entry")]?.items("operations").first(where: { $0.fieldID == "folders" }),
                  folders["execution"] == inbox["execution"], folders["connection"] == inbox["connection"],
                  folders.strings("availability") == ["view"],
                  inbox.strings("availability") == ["view"],
                  let message = inbox["output"]?["properties"]?["items"]?["items"],
                  Set(message.strings("required")).isSuperset(of:["id","version","account","subject","sender","date","folder","unread","starred"])
            else { return nil }
            var allowed = Set(connector.strings("operations"))
            let scopes = account.strings("scopes")
            for (operation,scope) in [("change","mail.organize"),("trash","mail.trash")] {
                let action = ComponentJSON.object(["operation":.string(operation)])
                guard scopes.contains(scope), let op = nativeHostOperation(action,page:view),
                      op["execution"]?["capability"] == .string("service"),
                      op["execution"]?["action"] == .string("update"),
                      op["execution"]?["profile"] == inbox["execution"]?["profile"],
                      op["connection"] == inbox["connection"], op.strings("availability").contains("view")
                else { allowed.remove(operation); continue }
            }
            allowed = InboxAccount.authorized(allowed, scopes:scopes)
            for action in InboxAttachmentAction.allCases where allowed.contains(action.rawValue) {
                let entry = ComponentJSON.object(["operation":.string(action.rawValue)])
                guard let operation = nativeHostOperation(entry,page:view),
                      action.accepts(operation,profile:account.text("declaration")),
                      action != .save || (allowed.contains("filelist") && InboxAttachmentAction.hasOutput(connector) &&
                        nativeFileAction(.object(["operation":.string("filelist")]),page:view) == "list") else {
                    allowed.remove(action.rawValue)
                    continue
                }
            }
            let label = accountLabel(account)
            return InboxAccount(binding:view, account:account.fieldID, label:label,
                                operations:allowed)
        }
        let candidates = pages("view")
        guard candidates.contains(current), let first = account(current) else { return [] }
        var seen: Set<String> = [first.account]
        let rows = [first] + candidates.compactMap { view -> InboxAccount? in
            guard view != current, let next = account(view), seen.insert(next.account).inserted else { return nil }
            return next
        }
        let labels = MailAccountCaption.labels(rows.map { ($0.label, $0.binding.text("connector")) })
        return zip(rows, labels).map { row, label in
            InboxAccount(binding: row.binding, account: row.account, label: label, operations: row.operations)
        }
    }
}

struct InboxGroup<Panel: View, Management: View>: View {
    let title: String
    @ViewBuilder let management: () -> Management
    let accounts: [InboxAccount]
    let panel: (InboxAccount) -> Panel
    @ViewState private var selected: Set<String>
    init(title: String, accounts: [InboxAccount], panel: @escaping (InboxAccount) -> Panel,
         @ViewBuilder management: @escaping () -> Management) {
        self.title = title
        self.accounts = accounts
        self.panel = panel
        self.management = management
        _selected = ViewState(initialValue: Set(accounts.prefix(1).map(\.id)))
    }

    var body: some View {
        let visible = accounts.filter { selected.contains($0.id) }
        VStack(alignment: .leading, spacing: 0) {
            if accounts.count == 1, let account = visible.first {
                inbox(account)
            } else {
                WorkspacePageLayout(title, id: "component-header") {
                    EmptyView()
                } content: {
                    ComponentPageScroll {
                        VStack(alignment: .leading, spacing: 16) {
                            if accounts.isEmpty {
                                Text(L10n.text("No inbox is available. Check mail access in Area Settings."))
                            } else if visible.isEmpty {
                                Text(L10n.text("Select an available inbox to continue."))
                                    .foregroundStyle(DesktopSecondary())
                            }
                            ForEach(visible) { account in
                                if account.id != visible.first?.id { Divider() }
                                inbox(account).environment(\.componentPagePlacement, .account)
                            }
                        }
                    }
                }
            }
            ComponentPageFooter {
                if accounts.count > 1 || (visible.isEmpty && !accounts.isEmpty) { controls(visible) }
                management()
            }
        }
        .onChange(of: accounts.map(\.id)) { _, current in selected.formIntersection(current) }
    }

    private func inbox(_ account: InboxAccount) -> some View {
        panel(account)
            .environment(\.componentReference, nil)
            .environment(\.recordOffer, nil)
    }

    @ViewBuilder private func controls(_ visible: [InboxAccount]) -> some View {
        HStack(spacing: 6) {
            DesktopActionMenu {
                ForEach(accounts) { account in
                    Toggle(account.label, isOn:Binding(get:{ selected.contains(account.id) },set:{ enabled in
                        if enabled { selected.insert(account.id) }
                        else if visible.count > 1 { selected.remove(account.id) }
                    })).disabled(visible.count == 1 && selected.contains(account.id))
                }
            } label: {
                Label(L10n.text("Inboxes"),systemImage:"tray.2")
            }
            .fixedSize().accessibilityIdentifier("component-inboxes")
            Text("\(visible.count) / \(accounts.count)").monospacedDigit().foregroundStyle(DesktopSecondary())
        }
        if visible.count < accounts.count {
            Button(accounts.count > 1 ? L10n.text("View together") : L10n.text("Open view")) { selected = Set(accounts.map(\.id)) }
                .buttonStyle(.desktopFlat).accessibilityIdentifier("component-inboxes-together")
        }
    }
}

extension InboxAccount {
    /// A cursor belongs to the exact query and grant that issued it.
    static func fields(_ next:ComponentJSON, after old:ComponentJSON) -> ComponentJSON {
        filters.contains { next[$0] != old[$0] } ? next.updating("cursor",.string("")) : next
    }

    /// List, body, draft, sender and file grants are independent. File reads
    /// also require their own bound resource, checked by the host.
    static func authorized(_ operations: Set<String>, scopes: [String]) -> Set<String> {
        // Agent replies and forwards have separate reviewed actions. Ordinary
        // inboxes use compose and cannot inherit those grants by operation ID.
        var allowed = operations.subtracting(["reply", "forward"])
        for (scope, actions) in [
            ("mail.list", ["inbox","folders","thread","find"]),
            ("mail.body", ["open","compose","extract"]),
            ("mail.draft", ["localdrafts","localopen","localdraft","draft","reopen"]),
            ("mail.send", ["identities","send","reconcile"]),
            ("mail.attachment", ["filelist","fileinspect","attach"] + InboxAttachmentAction.allCases.map(\.rawValue)),
            ("mail.organize", ["change"]), ("mail.trash", ["trash"]),
            ("mail.folderRename", ["folderrename"]), ("mail.folderDelete", ["folderdelete"])
        ] where !scopes.contains(scope) { allowed.subtract(actions) }
        let grants = Set(scopes)
        if !grants.contains("mail.agent") || grants.isDisjoint(with:["mail.local","mail.cloud"]) {
            allowed.subtract(["find","extract"])
        }
        if !MailWidgetCounter.prerequisites.isSubset(of:grants) { allowed.remove("refresh") }
        for item in MailWidgetCounter.allCases where !item.allowed(by:grants) { allowed.remove(item.rawValue) }
        return allowed
    }

    /// These controls were written for older renderers that expose opaque
    /// continuation tokens. Replace only that exact fallback, not other hints.
    static func filterControls(_ nodes:[ComponentJSON], result:ComponentJSON?) -> [ComponentJSON] {
        guard let cursor = nodes.firstIndex(where:{ $0.fieldID == "cursor" && $0.text("type") == "search" }),
              cursor >= 2, nodes[cursor - 2].text("type") == "text",
              nodes[cursor - 1].items("children").last?.strings("fields") == ["next"] else { return nodes }
        let remaining = nodes.dropFirst(cursor+1).filter { node in
            guard let value = node.items("children").last, value.text("source") == "inbox",
                  let field = value.strings("fields").first, ["status","reason","retryAfter"].contains(field)
            else { return true }
            return field == "retryAfter" && result?[field] != nil
        }
        return Array(nodes[..<(cursor-2)]) + remaining
    }

    static func notice(for value:ComponentJSON?) -> String? {
        guard let value else { return nil }
        switch value.text("status") {
        case "ok", "empty": return nil
        default: return ExternalServiceState.notice(value)?.message ?? L10n.text("Operation unavailable.")
        }
    }
}

struct InboxTools: View {
    @Binding var state: ComponentJSON
    let response: ComponentJSON?
    let refresh: () -> Void
    let select: (() -> Void)?

    var body: some View {
        VStack(alignment:.leading, spacing:8) {
            ViewThatFits(in:.horizontal) {
                HStack { buttons }.fixedSize()
                VStack(alignment:.leading) { buttons }
            }.buttonStyle(.desktopFlat)
            if let reason = InboxAccount.notice(for:response) {
                Label(reason,systemImage:"exclamationmark.triangle").foregroundStyle(DesktopWarning())
            } else if response != nil && ComponentPage.rows(response).isEmpty {
                Text(L10n.text("No results")).foregroundStyle(DesktopSecondary())
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        Button { state = state.updating("filters",.bool(!state.flag("filters"))) } label: {
            Label(L10n.text("Filter"),systemImage:state.flag("filters") ? "chevron.up" : "line.3.horizontal.decrease")
        }
        if let select { Button(L10n.text("Select messages"),action:select) }
        if !state.text("cursor").isEmpty {
            Button(L10n.text("First page")) { state = state.updating("cursor",.string("")); refresh() }
        }
        if let next = response?["next"]?.stringValue, !next.isEmpty {
            Button(L10n.text("Next page")) { state = state.updating("cursor",.string(next)); refresh() }
        }
    }
}
