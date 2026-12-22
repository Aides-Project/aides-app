import AidesCore
import SwiftUI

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
            page.sources.count == 2 && page.sources.allSatisfy {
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
            let label = account.fieldName + " · " + String(connector.fieldID.prefix(8))
            return InboxAccount(binding:view, account:account.fieldID, label:label,
                                operations:Set(connector.strings("operations")))
        }
        let candidates = pages("view")
        guard candidates.contains(current), let first = account(current) else { return [] }
        var seen: Set<String> = [first.account]
        return [first] + candidates.compactMap { view in
            guard view != current, let next = account(view), seen.insert(next.account).inserted else { return nil }
            return next
        }
    }
}

struct InboxGroup<Panel: View>: View {
    let accounts: [InboxAccount]
    let panel: (InboxAccount) -> Panel
    @ViewState private var selected: Set<String>
    init(accounts: [InboxAccount], panel: @escaping (InboxAccount) -> Panel) {
        self.accounts = accounts
        self.panel = panel
        _selected = ViewState(initialValue:Set(accounts.prefix(1).map(\.id)))
    }

    var body: some View {
        let visible = accounts.filter { selected.contains($0.id) }
        VStack(alignment:.leading,spacing:16) {
            if accounts.count > 1 {
                HStack {
                    Menu {
                        Button(L10n.text("All inboxes")) { selected = Set(accounts.map(\.id)) }
                        Divider()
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
                    Text("\(visible.count) / \(accounts.count)").monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    if visible.count == 1 {
                        Button(L10n.text("View together")) { selected = Set(accounts.map(\.id)) }
                            .buttonStyle(.desktopFlat)
                    }
                }
            }
            ForEach(visible) { account in
                Divider()
                panel(account)
                    .environment(\.componentReference,nil)
                    .environment(\.recordOffer,nil)
            }
        }
    }
}
