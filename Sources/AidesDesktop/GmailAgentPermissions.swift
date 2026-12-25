import AidesCore
import SwiftUI

/// Chat-only OAuth profile. Never treat this connection as an inbox, an
/// attachment browser or a source of background widget counts.
enum GmailAgentPermissions {
    static let entry = "gmailagent"
    static let origin = "https://gmailmcp.googleapis.com"
    static let scopes = ["mail.agent", "mail.list", "mail.local", "mail.body",
                         "mail.organize", "mail.trash", "mail.draft", "mail.send", "mail.forward", "mail.attachment"]

    static func matches(_ choices: [ComponentJSON]) -> Bool {
        choices.count == 1 && choices[0].fieldID == entry && choices[0].text("origin") == origin
    }

    static func matches(_ account: ComponentJSON, installation: String) -> Bool {
        account.text("installation") == installation && account.text("entry") == entry &&
            account.text("declaration") == entry && account.text("origin") == origin && account.text("method") == "oauth"
    }

    /// A broad Google grant never implies a local grant. Do not silently
    /// check another switch to satisfy a prerequisite.
    static func validSelection(_ values: [String]) -> Bool {
        let selected = Set(values)
        let forwarding = selected.contains("mail.forward")
        return selected.count == values.count && selected.isSubset(of: scopes) &&
            selected.isSuperset(of: ["mail.agent", "mail.list"]) &&
            selected.contains("mail.local") &&
            (!selected.contains("mail.send") || selected.contains("mail.draft")) &&
            selected.contains("mail.attachment") == forwarding &&
            (!forwarding || selected.isSuperset(of: ["mail.body", "mail.send"]))
    }

    static func label(_ scope: String) -> String {
        switch scope {
        case "mail.draft": L10n.text("Create Gmail drafts after review")
        case "mail.send": L10n.text("Send or reply after review")
        case "mail.attachment": L10n.text("Check attachments before forwarding")
        default: ComponentMailProfile.permissionLabel(scope, sending: false)
        }
    }
}

struct GmailAgentAccountPermissions: View {
    let scopes: [String]
    @Binding var draft: ComponentAccountDraft

    var body: some View {
        let offered = GmailAgentPermissions.scopes.filter(scopes.contains)
        if !offered.isEmpty {
            Text(L10n.text("Gmail Agent requires message listing and a local model. Cloud models are unavailable because data deletion has not been verified."))
                .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
            if offered.contains("mail.draft") {
                Text(L10n.text("Sending requires draft access. Replies also require message bodies. Review each draft and each send separately."))
                    .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if offered.contains("mail.forward") {
                Text(L10n.text("Forwarding requires message bodies, draft, send and attachment permissions. Google also requires broad Gmail modification access."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning()).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(offered, id: \.self) { scope in
                Toggle(isOn: Binding(get: { draft.scopes.contains(scope) }, set: {
                    draft.setMailScope(scope, enabled: $0)
                })) {
                    Text(verbatim: GmailAgentPermissions.label(scope)).fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.switch).help(scope).accessibilityIdentifier(scope)
            }
        }
    }
}
