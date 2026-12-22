import AidesCore
import SwiftUI

extension ComponentMailProfile {
    var title: String {
        let direction = sending ? L10n.text("Outgoing mail · SMTP") : L10n.text("Incoming mail · IMAP")
        return preset ? "iCloud · " + direction : direction
    }

    func permissionLabel(_ scope: String) -> String {
        switch scope {
        case "mail.list": L10n.text("List folders and message headers")
        case "mail.body": L10n.text("Read message bodies")
        case "mail.attachment": sending ? L10n.text("Add attachments") : L10n.text("Access attachments")
        case "mail.organize": L10n.text("Organize messages and restore from Trash")
        case "mail.trash": L10n.text("Move messages to Trash")
        case "mail.draft": sending ? L10n.text("Stage drafts on this host") : L10n.text("Save and reopen drafts")
        case "mail.send": L10n.text("Send after review")
        case "mail.sync": L10n.text("Refresh unread count in the background")
        case "mail.agent": L10n.text("Allow selected mail actions in Chat")
        case "mail.local": L10n.text("Share approved excerpts with local models")
        case "mail.cloud": L10n.text("Share approved excerpts with cloud models")
        default: scope
        }
    }
}

struct ComponentMailForm: View {
    let profile: ComponentMailProfile
    let replacing: ComponentJSON?
    @Binding var draft: ComponentAccountDraft
    @Binding var secret: String

    private var endpoint: String? {
        profile.endpoint(draft.mailServer, privateNetwork:draft.privateNetwork)
    }

    var body: some View {
        Section {
            Text(profile.title).desktopUIFont(.headline)
            if let replacing {
                Text(verbatim: replacing.fieldName + " · " + String(replacing.fieldID.prefix(8)))
                Text(L10n.text("Use the same account and keep or reduce its scopes. Review bindings in every Area before using them again."))
                    .desktopUIFont(.callout)
            } else {
                TextField("",text:$draft.name).desktopInput(label:L10n.text("Account name"))
                TextField("",text:$draft.subject)
                    .desktopInput(label:profile.sending ? L10n.text("Full sender address") : L10n.text("IMAP username"))
                    .onChange(of:draft.subject) { secret = "" }
                if !draft.subject.isEmpty && !profile.acceptsLogin(draft.subject.trimmed) {
                    Text(L10n.text("Check the login and choose the matching mail provider."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                }
                if !profile.preset { customServer }
            }
            if let endpoint {
                Text(verbatim:endpoint).desktopUIFont(.callout).textSelection(.enabled)
            }
            if profile.preset {
                Text(L10n.text("Enable two-factor authentication for your Apple Account and create a separate app-specific password for this connection."))
                    .desktopUIFont(.callout)
                if let url = URL(string:"https://account.apple.com/") {
                    Link(L10n.text("Manage app-specific passwords"), destination:url).desktopLink()
                }
            } else {
                Text(L10n.text("Use two-factor authentication and a separate app-specific password for each connection."))
                    .desktopUIFont(.callout)
            }
            SecureField("",text:$secret).desktopInput(label:L10n.text("App-specific password"))
        }
        Section {
            Text(profile.sending ?
                 L10n.text("Sending requires both permissions to stage and send. Review the draft on this host before each send.") :
                 L10n.text("To send a reply, open a separate SMTP account and enter the recipients and text you approve. Attach files again."))
                .desktopUIFont(.callout)
            ForEach(profile.permissions.filter { replacing?.strings("scopes").contains($0) ?? true },id:\.self) { scope in
                Toggle(profile.permissionLabel(scope),isOn:Binding(get:{ draft.scopes.contains(scope) },set:{ enabled in
                    var values = Set(draft.scopes)
                    if enabled { values.insert(scope) } else { values.remove(scope) }
                    draft.scopeText = values.sorted().joined(separator:", ")
                })).toggleStyle(.switch).help(scope)
            }
            if profile.sending && !draft.scopes.contains("mail.send") {
                Text(L10n.text("An SMTP connection requires permission to send."))
                    .desktopUIFont(.caption).foregroundStyle(.secondary)
            }
        } header: {
            DesktopSectionHeader(L10n.text("Account permissions"))
        }
    }

    @ViewBuilder private var customServer: some View {
        TextField("",text:$draft.mailServer.host,prompt:Text(verbatim:profile.sending ? "smtp.example.com" : "imap.example.com"))
            .desktopInput(label:L10n.text("Mail server"))
            .onChange(of:draft.mailServer) { _,_ in
                draft.privateNetwork = false
                secret = ""
            }
        HStack {
            TextField("",text:$draft.mailServer.port).desktopInput(label:L10n.text("Port"))
            if profile.sending {
                Picker(L10n.text("Encryption"),selection:$draft.mailServer.startTLS) {
                    Text(verbatim:"TLS").tag(false)
                    Text(verbatim:"STARTTLS").tag(true)
                }.desktopSelectionControl().onChange(of:draft.mailServer.startTLS) { _,startTLS in
                    if draft.mailServer.port == (startTLS ? "465" : "587") {
                        draft.mailServer.port = startTLS ? "587" : "465"
                    }
                }
            } else { Text(verbatim:"TLS") }
        }
        if !draft.mailServer.host.isEmpty && endpoint == nil {
            Text(L10n.text("Check the server name, provider and port (1–65535)."))
                .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
        }
        Toggle(L10n.text("Allow this private network endpoint"),isOn:$draft.privateNetwork)
            .toggleStyle(.switch).disabled(endpoint == nil).onChange(of:draft.privateNetwork) { secret = "" }
    }
}
