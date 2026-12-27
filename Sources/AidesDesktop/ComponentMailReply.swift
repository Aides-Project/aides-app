import AidesCore
import SwiftUI

struct MailReplyDestination: Identifiable, Equatable {
    let binding: ComponentJSON
    let label: String
    var id: String { binding.fieldID }
}

/// Hold one user-selected pair of frozen Views. No subscription to a global
/// clipboard or "last draft", and no attachment or local revision transfer.
struct MailReplyDraft: Identifiable {
    let id = UUID()
    let source: ComponentJSON
    let sender: MailReplyDestination
    let epoch: UUID
    private let letter: [String:ComponentJSON]
    private static let fields = ["from","to","cc","bcc","replyTo","subject","body","source","sourceTitle"]

    init?(source:ComponentJSON,sender:MailReplyDestination,epoch:UUID,state:ComponentJSON) {
        guard UUID(uuidString:source.fieldID) != nil, !state.text("source").isEmpty,
              !state.text("source").contains("."), !state.text("sourceTitle").isEmpty,
              !state.text("from").isEmpty, Self.fields.allSatisfy({ state[$0]?.stringValue != nil }) else { return nil }
        self.source = source
        self.sender = sender
        self.epoch = epoch
        letter = (state.objectValue ?? [:]).filter { Self.fields.contains($0.key) }
    }

    @MainActor
    func current(_ client:ComponentClient) -> Bool {
        client.epoch == epoch && client.mailSenders(for:source).contains(sender)
    }

    /// Continuing a reply copies the original text but creates a new
    /// identity token. Only user-facing edits or new attachments can be lost.
    func hasEdits(_ form: ComponentActionForm, page: ComponentPage) -> Bool {
        let fields = form.fields
        if form.stagedMailRow(page) != nil { return false }
        if form.submittedFields == fields, form.submittedRow == .null,
           let action = form.actionID, ["send", "localdraft"].contains(action),
           form.result?.text("status") == "verified" { return false }
        guard let editor = page.editor, fields.flag(editor.show) || editor.nonempty(fields) else { return false }
        return !fields.text("attachments").isEmpty ||
            Self.fields.contains { $0 != "source" && fields[$0] != letter[$0] }
    }

    func opening(_ page:ComponentPage,state:ComponentJSON,data:[String:ComponentJSON]) -> ComponentJSON? {
        guard let editor = page.editor, let selection = editor.selection,
              selection.id == "identity", selection.source == "identities", selection.key == "identity",
              selection.field == "from", selection.target == "from",
              Set(editor.fields) == Set(Self.fields + ["attachments"]),
              let matches = data["identities"]?.items("items"), matches.count == 1,
              let account = matches.first, account["from"] == letter["from"],
              let token = account["identity"]?.stringValue, !token.isEmpty, !token.contains("."),
              let original = letter["source"]?.stringValue else { return nil }
        let content = ["imap1",source.fieldID,token,original].joined(separator:".")
        guard content.utf8.count <= 8192 else { return nil }
        // All automatic data sources have already loaded, and editor state
        // cannot be used as their input (PresentationEditor validation).
        var next = editor.newEntry(state)
        for (key,value) in letter { next = next.updating(key,value) }
        return next.updating("source",.string(content)).updating("identity",.string(token))
    }
}

extension ComponentClient {
    func mailSenders(for source:ComponentJSON) -> [MailReplyDestination] {
        let views = pages("view")
        guard project == nil, areaEnabled, views.contains(source),
              let package = installations.first(where:{ $0["id"] == source["installation"] }),
              isMember(package), !package.flag("invalid"), !package.flag("incompatible"),
              let receiver = ComponentMailProfile(rawValue:source.text("entry")), !receiver.sending,
              mailAccount(source,profile:receiver)?.strings("scopes").contains("mail.body") == true,
              mailOperation("compose",action:"read",view:source) != nil else { return [] }
        let profile: ComponentMailProfile = receiver.preset ? .icloudsmtp : .smtp
        let rows = views.compactMap { view -> MailReplyDestination? in
            guard view["installation"] == source["installation"], view["area"] == source["area"],
                  let account = mailAccount(view,profile:profile),
                  Set(account.strings("scopes")).isSuperset(of:["mail.draft","mail.send"]),
                  mailOperation("identities",action:"read",view:view) != nil,
                  let draft = mailOperation("draft",action:"create",view:view),
                  let send = mailOperation("send",action:"send",view:view) else { return nil }
            // Older packages only allow empty originals. Never silently
            // downgrade a reply to an unrelated new message.
            for operation in [draft,send] {
                for key in ["source","sourceTitle"] {
                    guard let field = operation["input"]?["properties"]?[key], field.text("type") == "string",
                          field["enum"] == nil, field["maxLength"]?.intValue == 8192 else { return nil }
                }
            }
            let label = accountLabel(account) + " (" + profile.title + ")"
            return MailReplyDestination(binding:view,label:label)
        }
        let labels = MailAccountCaption.labels(rows.map { ($0.label, $0.id) })
        return zip(rows, labels).map { MailReplyDestination(binding: $0.0.binding, label: $0.1) }
    }

    private func mailAccount(_ view:ComponentJSON,profile:ComponentMailProfile) -> ComponentJSON? {
        guard view.text("entry") == profile.rawValue,
              let connector = bindings.first(where:{ $0["id"] == view["connector"] }),
              connector["entry"] == view["entry"] else { return nil }
        return connections.first { account in
            account["id"] == connector["connection"] && account["installation"] == view["installation"] &&
                ComponentMailProfile.account(account) == profile
        }
    }

    func mailOperation(_ name:String,action:String,view:ComponentJSON) -> ComponentJSON? {
        let input = ComponentJSON.object(["operation":.string(name)])
        guard let op = nativeHostOperation(input,page:view),
              op["execution"]?["capability"] == .string("service"), op["execution"]?["action"] == .string(action),
              op["execution"]?["profile"]?["id"] == view["entry"], op["connection"] == view["entry"],
              op.strings("availability") == ["view"] else { return nil }
        return op
    }

    func canContinueMail(_ page:ComponentPage,view:ComponentJSON) -> Bool {
        let keys = ["from","to","cc","bcc","replyTo","subject","body","attachments","source","sourceTitle"]
        for name in ["draft","send"] {
            guard let action = page.action(name), action.text("operation") == name,
                  keys.allSatisfy({ action["input"]?[$0] == .string("$state." + $0) }) else { return false }
        }
        guard let send = page.action("send")?["input"], send["id"] == .string("$result.id"),
              send["version"] == .string("$result.version"), send["identity"] == .string("$state.identity"),
              page.sources.contains(where:{ $0.fieldID == "identities" && $0.text("operation") == "identities" }) else {
            return false
        }
        // Reject unexpected actions even if a modified package keeps the
        // same editor. No other service can receive these editor values.
        guard let connector = bindings.first(where:{ $0["id"] == view["connector"] }) else { return false }
        let enabled = Set(connector.strings("operations"))
        let service = ["identities":"read","localopen":"read","localdrafts":"read","reconcile":"read",
                       "localdraft":"create","draft":"create","attach":"create","send":"send"]
        return (page.sources + page.content.items("actions")).allSatisfy { entry in
            let name = entry.fieldID
            guard name == entry.text("operation") else { return false }
            if !enabled.contains(name) { return true } // Disabled actions are neither read nor dispatched.
            if let action = service[name] { return mailOperation(name,action:action,view:view) != nil }
            if name == "filelist" { return nativeFileAction(entry,page:view) == "list" }
            if name == "fileinspect" { return nativeFileAction(entry,page:view) == "read" }
            if name == "status", let op = nativeHostOperation(entry,page:view) {
                return op["execution"]?["capability"] == .string("account") &&
                    op["execution"]?["action"] == .string("status") && op["connection"] == view["entry"]
            }
            return false
        }
    }
}

extension ComponentActionForm {
    /// The renderer can be remounted while a sheet is up. Recover only the
    /// exact form-level save, never a row action, edited draft or stale receipt.
    func stagedMailRow(_ page:ComponentPage) -> ComponentJSON? {
        guard submittedRow == .null, submittedFields == fields, actionID == "draft",
              page.editor?.saved(page.action("draft"),result:result) == true,
              let result, !result.text("id").isEmpty, !result.text("version").isEmpty else { return nil }
        return submittedRow
    }
}

struct MailReplyMenu: View {
    let workspace: Workspace
    let client: ComponentClient
    let source: ComponentJSON
    let fields: ComponentJSON
    @ViewState private var draft: MailReplyDraft?

    var body: some View {
        let senders = client.mailSenders(for:source)
        VStack(alignment:.leading,spacing:6) {
            if senders.isEmpty {
                Text(L10n.text("Connect a sending account for this mailbox in Area Settings."))
                    .foregroundStyle(ReviewSecondary())
            } else {
                DesktopActionMenu {
                    ForEach(senders) { sender in
                        Button(sender.label) {
                            guard client.mailSenders(for:source).contains(sender) else { return }
                            draft = MailReplyDraft(source:source,sender:sender,epoch:client.epoch,state:fields)
                        }
                    }
                } label: {
                    Label(L10n.text("Continue to sending account"),systemImage:"square.and.pencil")
                }.fixedSize(horizontal:false,vertical:true)
                 .accessibilityIdentifier("component-continue-to-smtp")
                Text(ccText("Continue editing without sending. Choose the same mailbox and select attachments again.", "继续编辑，不会发送。请选择同一邮箱，并在发件账户中重新选择附件。"))
                    .desktopUIFont(.caption).foregroundStyle(ReviewSecondary())
            }
        }.fixedSize(horizontal:false,vertical:true)
        .sheet(item:$draft) { item in
            MailReplySheet(workspace:workspace,client:client,draft:item)
        }
    }
}

private struct MailReplySheet: View {
    let workspace: Workspace
    let client: ComponentClient
    let draft: MailReplyDraft
    @Environment(\.dismiss) private var dismiss
    @ViewState private var confirming = false
    @ViewState private var hasEdits = false
    @ViewState private var blocked = false

    private func close() {
        guard !blocked, !confirming else { return }
        if hasEdits { confirming = true } else { dismiss() }
    }

    var body: some View {
        VStack(spacing:12) {
            let online = workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition
            let current = draft.current(client) && online
            HStack {
                DesktopSectionHeader(L10n.text("Email draft"))
                Spacer()
                Button(L10n.text("Close"), action: close)
                    .disabled(blocked)
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.desktopFlat)
                    .accessibilityIdentifier("mail-draft-close")
            }
            Divider()
            if current {
                ScrollViewReader { scroll in
                    ScrollView {
                        ReviewField(title: L10n.text("Account"), value: draft.sender.label)
                        Text(L10n.text("You can review the recipients and attachments again before sending. Closing this draft does not send it."))
                            .desktopUIFont(.callout).foregroundStyle(ReviewSecondary())
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 10)
                        ComponentPanel(workspace:workspace,client:client,binding:draft.sender.binding,
                            alias:client.entryTitle(draft.sender.binding),label:client.pagePresentation(draft.sender.binding).label,
                            inbox:nil,scroll:scroll,navigate:{ _ in false },daySelection:.constant(nil),continuedMail:draft)
                            .environment(\.componentReference,nil).environment(\.recordOffer,nil)
                    }
                }
            } else {
                Text(!online
                     ? ccText("Reconnect to the workspace to verify the sending account.", "请重新连接工作区以核实发件账户。")
                     : ccText("The sending account or its permissions changed. Close this draft and select the account again.", "发件账户或权限已更改。请关闭此草稿，重新选择发件账户。"))
                    .foregroundStyle(ReviewSecondary())
            }
        }.desktopUIFont(.body).privacySensitive().padding(16).reviewSheetSize(width: 760, height: 680)
            .onPreferenceChange(SettingsDraftKey.self) { hasEdits = $0 }
            .onPreferenceChange(SettingsBusyKey.self) { blocked = $0 }
            .interactiveDismissDisabled()
            .modalBackdropDismiss(lease: WorkspaceRouteLease(workspace),
                                  disabled: confirming || blocked) { close() }
            .confirmationDialog(L10n.text("Close this sending draft? Unsaved edits will be lost."),isPresented:$confirming,
                                titleVisibility:.visible) {
                Button(ccText("Discard unsaved edits", "丢弃未保存的编辑"),role:.destructive) { if !blocked { dismiss() } }
                Button(L10n.text("Keep editing"),role:.cancel) {}
            }
    }
}
