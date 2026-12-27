import AidesCore
import SwiftUI

extension MailConsent {
    var title: String {
        switch self {
        case .gmail: ccText("Manual Gmail access", "手动访问 Gmail")
        case .gmailagent: ccText("Gmail for local agents", "供本地智能体使用的 Gmail")
        case .fastmail: "Fastmail"
        case .outlook: "Outlook"
        }
    }

    var notice: String {
        switch self {
        case .gmail:
            L10n.text("Use Gmail in the Email view only. This connection cannot share messages with models or refresh in the background.")
        case .gmailagent:
            L10n.text("Use a separate Google sign-in for private tasks through Gmail MCP. Google may ask for additional confirmation.")
        case .fastmail:
            L10n.text("Sign in to the primary Fastmail mailbox. Aliases share its inbox. Choose a verified sender when writing a message.")
        case .outlook:
            L10n.text("Sign in to the Microsoft account that owns the mailbox. Outlook and OneDrive require separate permission.")
        }
    }

    func label(_ scope: String) -> String {
        if google, scope == "mail.cloud" { return ccText("Previous cloud permission unavailable", "原云端权限已不可用") }
        if self == .gmailagent { return GmailAgentPermissions.label(scope) }
        if self == .gmail {
            if scope == "mail.folderRename" { return L10n.text("Rename Gmail labels") }
            if scope == "mail.folderDelete" { return L10n.text("Delete Gmail labels") }
        }
        return MailWidgetCounter.allCases.first { $0.scope == scope }?.label ??
            ComponentMailProfile.permissionLabel(scope,sending:false)
    }

    func summary(_ scopes: [String]) -> String {
        let labels = scopes.map(label)
        return ([title] + labels).joined(separator: "\n")
    }

    func providerSummary(_ selected: Set<String>) -> String {
        requested(selected).map {
            $0.replacingOccurrences(of:"https://www.googleapis.com/auth/",with:"")
                .replacingOccurrences(of:"urn:ietf:params:jmap:",with:"")
        }.sorted().joined(separator:", ")
    }
}

struct MailConsentForm: View {
    let route: MailConsent
    let host: ComponentJSON
    let scopes: [String]
    let recovery: Bool
    @Binding var draft: ComponentAccountDraft

    var body: some View {
        Text(verbatim:route.title).desktopUIFont(.headline)
        Text(verbatim:route.notice).desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
        if recovery {
            Text(L10n.text("Review each permission again. After reducing access, check the operations and schedules in each Area."))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
        }
        if route == .gmailagent {
            GmailAgentAccountPermissions(scopes:scopes,draft:$draft)
        } else {
            if scopes.contains("mail.send") {
                Text(L10n.text("Saving drafts and sending are separate permissions. Sending requires both and a review of each message."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            }
            if scopes.contains("mail.agent") {
                Text(L10n.text("To use mail in Chat, allow headers or bodies and choose which models may receive approved excerpts."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            }
            MailAccountPermissions(profile:nil,scopes:scopes,draft:$draft,route:route)
        }
        if !draft.scopes.isEmpty {
            if !Set(draft.scopes).isSubset(of:scopes) {
                Text(L10n.text("Some selected permissions are no longer available. Clear the selection and review it again."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning()).fixedSize(horizontal:false,vertical:true)
                Button(L10n.text("Clear mail permissions")) { draft.scopeText = "" }
            } else if route.valid(draft.scopes,profile:host) {
                LabeledContent(L10n.text("Service permission")) {
                    Text(verbatim:route.providerSummary(Set(draft.scopes)))
                        .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                }.desktopUIFont(.callout)
                Text(L10n.text("The provider may grant broader access. Aides uses only the actions you enable."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            } else {
                Text(route == .outlook && route.valid(draft.scopes)
                     ? L10n.text("This combination requires a Microsoft permission that the host cannot request. Review the selected actions.")
                     : L10n.text("Review the required mail permissions before signing in."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning()).fixedSize(horizontal:false,vertical:true)
            }
        }
    }
}
