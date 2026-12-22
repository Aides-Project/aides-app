import AidesCore
import SwiftUI

extension ComponentJSON {
    var accountDetail: String {
        [text("origin"), text("declaration"), strings("scopes").joined(separator:", ")]
            .filter { !$0.isEmpty }.joined(separator:" · ")
    }
}

struct ReplaceComponentAccount: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    let item: ComponentJSON
    let account: ComponentJSON
    @ViewState private var editing = false

    var body: some View {
        Button(L10n.text("Replace credential…")) { editing = true }
            .sheet(isPresented:$editing) {
                ComponentAccountEditor(workspace:workspace,client:client,revision:revision,item:item,
                    entry:.object(["id":.string(account.text("entry"))]), replacing:account)
            }
    }
}

/// The form keeps the secret out of the reusable binding draft and catalog.
/// Picking a different service discards everything specific to the former one.
struct ComponentAccountDraft {
    var name = ""
    var origin = ""
    var declaration = ""
    var method = "token"
    var subject = ""
    var scopeText = ""
    var endpoint = ""
    var privateNetwork = false
    var limited = false
    var expiry = Date.now.addingTimeInterval(3600)

    var scopes: [String] { scopeText.split(whereSeparator:{ $0.isWhitespace || $0 == "," }).map(String.init) }

    static func declarations(_ connector: ComponentJSON?) -> [ComponentJSON] {
        let ids = Set(connector?.items("operations").filter {
            $0["execution"]?.text("adapter") == "host"
        }.compactMap { $0["connection"]?.stringValue } ?? [])
        return connector?.items("connections").filter { ids.contains($0.fieldID) } ?? []
    }

    func fields(installation:String,entry:String,choices:[ComponentJSON],replacing:ComponentJSON?) -> [String:ComponentJSON]? {
        var payload = [String:ComponentJSON]()
        if let replacing {
            guard replacing.text("installation") == installation, replacing.text("entry") == entry,
                  ["token","appPassword"].contains(replacing.text("method")),
                  Set(scopes).isSubset(of:replacing.strings("scopes")) else { return nil }
            payload["connection"] = .string(replacing.fieldID)
        } else {
            guard !name.trimmed.isEmpty else { return nil }
            payload = ["installation":.string(installation),"entry":.string(entry),"name":.string(name.trimmed)]
            if choices.isEmpty {
                guard origin.trimmed.hasPrefix("https://") else { return nil }
                payload["origin"] = .string(origin.trimmed)
                return payload
            }
            guard let choice = choices.first(where:{ $0.fieldID == declaration }), !subject.trimmed.isEmpty,
                  ["appPassword","token"].contains(method), choice.text("origin").hasPrefix("https://") else { return nil }
            payload["subject"] = .string(subject.trimmed)
            payload["method"] = .string(method)
            payload["origin"] = choice["origin"]
            payload["declaration"] = choice["id"]
            if !endpoint.trimmed.isEmpty {
                payload["endpoint"] = .string(endpoint.trimmed)
                payload["privateNetwork"] = .bool(privateNetwork)
            }
        }
        guard !scopes.isEmpty, Set(scopes).count == scopes.count, !limited || expiry > .now else { return nil }
        payload["scopes"] = .array(scopes.map(ComponentJSON.string))
        if limited { payload["expiresAt"] = .number(expiry.timeIntervalSince1970.rounded(.up)) }
        return payload
    }
}

struct ComponentAccountEditor: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    let item: ComponentJSON
    let entry: ComponentJSON
    var replacing: ComponentJSON?
    @ViewState private var draft = ComponentAccountDraft()
    @ViewState private var secret = ""
    @ViewState private var confirmDiscard = false
    @ViewState private var error: String?
    @Environment(\.dismiss) private var dismiss

    private var choices: [ComponentJSON] {
        ComponentAccountDraft.declarations(item["connectors"]?[entry.fieldID])
    }
    private var dirty: Bool {
        !secret.isEmpty || !draft.name.isEmpty || !draft.origin.isEmpty || !draft.subject.isEmpty ||
            !draft.endpoint.isEmpty || draft.limited || draft.scopeText != (replacing?.strings("scopes").joined(separator:", ") ?? "")
    }
    private var fields: [String:ComponentJSON]? {
        draft.fields(installation:item.fieldID,entry:entry.fieldID,choices:choices,replacing:replacing)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(replacing == nil ? L10n.text("Connect account") : L10n.text("Replace credential")).desktopUIFont(.title2)
            Label(item.packageLabel, systemImage:item.componentSymbol).desktopUIFont(.caption).foregroundStyle(.secondary)
            Form {
                if let replacing {
                    Text(verbatim: replacing.fieldName + " · " + String(replacing.fieldID.prefix(8)))
                    Text(verbatim: replacing.accountDetail).desktopUIFont(.callout)
                    Text(L10n.text("Use the same account and keep or reduce its scopes. Review bindings in every Area before using them again."))
                        .desktopUIFont(.callout)
                } else {
                    HStack {
                        TextField("",text:$draft.name).desktopInput(label:L10n.text("Account name"))
                        if !choices.isEmpty {
                            TextField("",text:$draft.subject).desktopInput(label:L10n.text("Account ID or username"))
                        }
                    }
                    if choices.isEmpty {
                        TextField("", text:$draft.origin, prompt:Text(verbatim:"https://api.example.com"))
                            .desktopInput(label:L10n.text("Service origin"))
                    } else { service }
                }
                if !choices.isEmpty || replacing != nil {
                    TextField("",text:$draft.scopeText).desktopInput(label:L10n.text("Scopes, separated by commas"))
                    Toggle(L10n.text("Limit access time"),isOn:$draft.limited).toggleStyle(.switch)
                    if draft.limited { DatePicker(L10n.text("Expires"),selection:$draft.expiry).desktopSelectionControl() }
                }
                SecureField("",text:$secret).desktopInput(label:draft.method == "token" ?
                    L10n.text("Access token") : L10n.text("App-specific password"))
            }.formStyle(.grouped).disabled(client.busy)
            if let error { Text(error).foregroundStyle(DesktopWarning()) }
            HStack {
                Button(L10n.text("Cancel")) {
                    if dirty { confirmDiscard = true } else { dismiss() }
                }.keyboardShortcut(.cancelAction).disabled(client.busy)
                Spacer()
                Button(replacing == nil ? L10n.text("Connect") : L10n.text("Replace credential")) { connect() }
                    .disabled(client.busy || !workspace.isLocalMode || secret.isEmpty || fields == nil)
            }
        }.padding(20).frame(width:540,height:choices.isEmpty && replacing == nil ? 395 : (replacing == nil ? 605 : 555))
        .interactiveDismissDisabled(client.busy || dirty)
        .alert(L10n.text("Discard unsaved changes?"), isPresented:$confirmDiscard) {
            Button(L10n.text("Keep editing"), role:.cancel) {}
            Button(L10n.text("Discard changes"), role:.destructive) { dismiss() }
        }
        .onAppear {
            if let replacing {
                draft.scopeText = replacing.strings("scopes").joined(separator:", ")
                draft.method = replacing.text("method")
            } else if choices.count == 1 { draft.declaration = choices[0].fieldID }
        }
        .onDisappear { secret = "" }
    }

    @ViewBuilder private var service: some View {
        Picker(L10n.text("Service origin"),selection:$draft.declaration) {
            Text(L10n.text("None")).tag("")
            ForEach(choices,id:\.fieldID) { choice in
                Text(verbatim:choice.fieldID + " · " + choice.text("origin")).tag(choice.fieldID)
            }
        }.desktopSelectionControl().onChange(of:draft.declaration) { _,_ in
            secret = ""
            draft.scopeText = ""
            draft.endpoint = ""
            draft.privateNetwork = false
        }
        Picker(L10n.text("Connection method"),selection:$draft.method) {
            Text(L10n.text("Access token")).tag("token")
            Text(L10n.text("App-specific password")).tag("appPassword")
        }.desktopSelectionControl().onChange(of:draft.method) { _,_ in secret = "" }
        DisclosureGroup(L10n.text("Custom endpoint (optional)")) {
            TextField("",text:$draft.endpoint).desktopInput(label:L10n.text("Service origin"))
                .onChange(of:draft.endpoint) { _,_ in draft.privateNetwork = false; secret = "" }
            if !draft.endpoint.trimmed.isEmpty {
                Toggle(L10n.text("Allow this private network endpoint"),isOn:$draft.privateNetwork).toggleStyle(.switch)
            }
        }
        if !draft.endpoint.trimmed.isEmpty {
            Text(verbatim:draft.endpoint.trimmed).desktopUIFont(.callout).textSelection(.enabled)
        }
    }

    private func connect() {
        Task {
            defer { secret = "" }
            do {
                guard workspace.isLocalMode, try workspace.authenticated().endpoint.isLoopback else { throw ServerError.insecureAddress }
                guard var payload = fields, client.installations.contains(item),
                      replacing.map(client.connections.contains) ?? true else { throw ServerError.invalidResponse }
                if !choices.isEmpty || replacing != nil { payload["workspaceID"] = client.catalog?["workspaceID"] }
                payload["secret"] = .string(secret)
                try await client.change(replacing == nil ? "connect" : "rotateAccount",payload,at:revision)
                dismiss()
            } catch { self.error = L10n.error(error.localizedDescription) }
        }
    }
}
