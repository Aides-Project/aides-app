import AidesCore
import SwiftUI

extension ComponentMailProfile {
    var title: String {
        let direction = sending ? ccText("Outgoing mail (SMTP)", "发送邮件（SMTP）") :
            ccText("Incoming mail (IMAP)", "接收邮件（IMAP）")
        return preset ? "iCloud " + direction : direction
    }

    static func permissionLabel(_ scope: String, sending: Bool) -> String {
        switch scope {
        case "mail.list": L10n.text("List folders and message headers")
        case "mail.body": L10n.text("Read message bodies")
        case "mail.attachment": sending ? L10n.text("Add attachments") : L10n.text("Access attachments")
        case "mail.organize": L10n.text("Organize messages and restore from Trash")
        case "mail.trash": L10n.text("Move messages to Trash")
        case "mail.draft": sending ? L10n.text("Stage drafts on the workspace host") : L10n.text("Save and reopen drafts")
        case "mail.send": L10n.text("Send after review")
        case "mail.forward": L10n.text("Forward messages after review")
        case "mail.sync": L10n.text("Refresh selected counts in the background")
        case "mail.folderRename": L10n.text("Rename mail folders")
        case "mail.folderDelete": L10n.text("Delete mail folders")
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
    let offered: [String]
    var reservedEndpoint = false
    var replacementLabel: String?
    @Environment(\.desktopTypography) private var type

    private var endpoint: String? {
        profile.endpoint(draft.mailServer, privateNetwork:draft.privateNetwork)
    }

    private var passwordReady: Bool {
        !reservedEndpoint && (replacing != nil || (endpoint != nil && profile.acceptsLogin(draft.subject.trimmed)))
    }

    var body: some View {
        Section {
            if let replacing {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: replacementLabel ?? replacing.fieldName)
                    Text(L10n.text("Use the same account and keep or reduce its scopes. Review bindings in every Area before using them again."))
                        .desktopUIFont(.callout)
                }
            } else {
                DesktopEditableField(L10n.text("Account name"), text: $draft.name, kind: .name)
                VStack(alignment: .leading, spacing: 6) {
                    DesktopEditableField(profile.sending ? L10n.text("Full sender address") : L10n.text("IMAP username"),
                                         text: $draft.subject)
                        .onChange(of:draft.subject) { secret = "" }
                    if !draft.subject.isEmpty && !profile.acceptsLogin(draft.subject.trimmed) {
                        Text(L10n.text("Check the login and choose the matching mail provider."))
                            .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                    }
                    if !profile.sending {
                        Text(L10n.text("For replies and forwards, use the same full email address for IMAP and SMTP. A username alone works for receiving only."))
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
                    }
                }
                if !profile.preset {
                    customServer
                }
            }
            if let endpoint {
                Text(verbatim:endpoint).desktopUIFont(.callout).textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 6) {
                if profile.preset {
                    Text(L10n.text("With two-factor authentication on, open Sign-In & Security in your Apple Account. Generate a different app-specific password for each connection. Never enter your Apple Account password here."))
                        .desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
                    profile.managePassword
                } else {
                    Text(L10n.text("Use two-factor authentication and a separate app-specific password for each connection."))
                        .desktopUIFont(.callout)
                }
                if reservedEndpoint {
                    Text(L10n.text("This service requires its own sign-in. Choose its dedicated connection."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                }
                DesktopEditableField(L10n.text("App-specific password"), text: $secret, secure: true)
                    .disabled(!passwordReady)
                if !secret.isEmpty && !ManualConnectionPolicy.validSecret(secret, declaration:profile.rawValue, subject:draft.subject.trimmed) {
                    Text(L10n.text("Check the password length and remove any surrounding spaces or line breaks."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                }
            }
        } header: {
            DesktopSectionHeader(profile.title)
        }
        Section {
            Text(profile.sending ?
                 L10n.text("Allow both staging and sending. Review the draft before each send.") :
                 L10n.text("Start with message headers. To send, add a separate SMTP connection in the same Area and review the message and attachments."))
                .desktopUIFont(.callout)
            MailAccountPermissions(profile:profile, scopes:profile.permissions.filter {
                if let replacing { return replacing.strings("scopes").contains($0) }
                return !MailWidgetCounter.optionalScopes.contains($0) || offered.contains($0)
            },draft:$draft)
            if profile.sending && !draft.scopes.contains("mail.send") {
                Text(L10n.text("An SMTP connection requires permission to send."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            } else if profile.sending && !draft.scopes.contains("mail.draft") {
                Text(L10n.text("You can check sending identities and receipts. Enable draft staging to submit a message."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            }
        } header: {
            DesktopSectionHeader(L10n.text("Account permissions"))
        }
    }

    @ViewBuilder private var customServer: some View {
        VStack(alignment: .leading, spacing: 6) {
            DesktopEditableField(L10n.text("Mail server"), text: $draft.mailServer.host,
                                 placeholder: profile.sending ? "smtp.example.com" : "imap.example.com")
                .onChange(of:draft.mailServer) { _,_ in
                    draft.privateNetwork = false
                    secret = ""
                }
            Text(L10n.text("For Gmail, Outlook, Fastmail or iCloud, use the dedicated connection. Enter only the server and encrypted port supplied by another provider."))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
        }
        VStack(alignment: .leading, spacing: 6) {
            SettingsPairLayout(labelWidthLimit: type.uiSize * 14) {
                DesktopEditableField(L10n.text("Port"), text: $draft.mailServer.port)
                if profile.sending {
                    DesktopPicker(L10n.text("Encryption"), selection: $draft.mailServer.startTLS, options: [
                        .init(false, "TLS"), .init(true, "STARTTLS")
                    ]).onChange(of: draft.mailServer.startTLS) { _, startTLS in
                        if draft.mailServer.port == (startTLS ? "465" : "587") {
                            draft.mailServer.port = startTLS ? "587" : "465"
                        }
                    }
                } else { Text(verbatim:"TLS") }
            }
            if !draft.mailServer.host.isEmpty && endpoint == nil {
                Text(L10n.text("Check the provider, server, encrypted port and private network setting."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
            }
        }
        Toggle(L10n.text("Allow this private network endpoint"),isOn:$draft.privateNetwork)
            .toggleStyle(.switch).disabled(draft.mailServer.host.trimmed.isEmpty).onChange(of:draft.privateNetwork) { secret = "" }
    }
}
