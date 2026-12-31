import AidesCore
import SwiftUI

struct CloudflareAccountForm: View {
    let replacing: ComponentJSON?
    let recovery: Bool
    let offered: [String]
    let availability: String?
    @Binding var draft: ComponentAccountDraft
    @Binding var secret: String
    var replacementLabel: String?

    private var browser: Bool { draft.method == "oauth" }
    var permissionOptions: [String] {
        CloudflareConnection.permissions.filter { scope in
            if browser { return CloudflareConnection.readOnly.contains(scope) && offered.contains(scope) }
            return replacing?.strings("scopes").contains(scope) ?? true
        }
    }

    private var browserAvailable: Bool { CloudflareConnection.allows(offered, method: "oauth") }

    var methods: [DesktopOption<String>] {
        [.init("token", L10n.text("API Token", id: "cloudflareAccountForm.apiToken")),
         .init("oauth", "OAuth", disabled: !browserAvailable)]
    }

    var method: Binding<String> {
        Binding(get: { draft.method }, set: { value in
            guard value != draft.method, methods.contains(where: { $0.value == value && !$0.disabled }) else { return }
            secret = ""
            draft.selectCloudflareMethod(value)
        })
    }

    var body: some View {
        Section {
            if let replacing {
                SettingsDetail(L10n.text("Account name"), value: replacementLabel ?? replacing.fieldName)
                note(L10n.text("Use the same account and keep or reduce its scopes. Review bindings in every Area before using them again."))
            } else {
                if !recovery {
                    VStack(alignment: .leading, spacing: 6) {
                        DesktopPicker(L10n.text("Connection method"), selection: method, options: methods)
                        if !browserAvailable {
                            Text(L10n.text("Browser sign-in unavailable"))
                                .desktopUIFont(.callout, weight: .medium)
                            note(ComponentAccountAccess.Failure.unavailable(standard: false, status: availability))
                        }
                    }
                }
                DesktopEditableField(L10n.text("Account name"), text: $draft.name, kind: .name)
                VStack(alignment: .leading, spacing: 6) {
                    DesktopEditableField(L10n.text("Cloudflare Account ID"), text: $draft.subject)
                    let invalid = !draft.subject.isEmpty && !CloudflareConnection.validID(draft.subject.trimmed)
                    Text(L10n.text("Enter the 32 lowercase hexadecimal characters of the Account ID, not a Zone ID."))
                        .desktopUIFont(.caption).foregroundStyle(invalid ? AnyShapeStyle(DesktopWarning()) : AnyShapeStyle(DesktopSecondary()))
                }
            }
            SettingsDetail(L10n.text("Service"), value: CloudflareConnection.origin)
            if browser {
                note(L10n.text("Confirm the same account in Cloudflare. Aides requests Account Settings Read to verify it, Zone Read to list zones and offline access to renew this connection."))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    note(L10n.text("Use a restricted user API token for the selected resources. Never enter a Global API Key. Grant Zone Read to list zones and DNS Read only to view records."))
                    DesktopEditableField(L10n.text("Cloudflare API token"), text: $secret, secure: true)
                    if !secret.isEmpty && !CloudflareConnection.validToken(secret) {
                        Text(L10n.text("Check the token for spaces or extra characters."))
                            .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                    }
                    if !draft.scopes.contains("account.read") {
                        note(L10n.text("Testing this token checks only whether it is active. Aides checks zone access when you read a zone."))
                    }
                }
            }
        }
        Section {
            note(L10n.text("Choose one resource and its allowed operations separately in each Area."))
            ForEach(permissionOptions, id: \.self) { scope in permission(scope) }
            if draft.scopes.isEmpty {
                note(L10n.text("Select at least one permission to continue."))
            } else if !browser && !Set(draft.scopes).isDisjoint(with: ["dns.write", "cache.purge"]) {
                note(L10n.text("DNS changes require Zone Read, DNS Read and DNS Write. Clearing cache requires Zone Read and Cache Purge. Each change needs separate approval."))
            }
            DisclosureGroup(L10n.text("Permission codes")) {
                ForEach(permissionOptions, id: \.self) { scope in
                    SettingsDetail(label(scope), value: scope)
                }
                if browser {
                    SettingsDetail(L10n.text("Requested from Cloudflare"),
                                   value: CloudflareConnection.external(draft.scopes).sorted().joined(separator: "\n"))
                }
            }
        } header: {
            DesktopSectionHeader(L10n.text("Account permissions"))
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim:text).desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
    }

    private func permission(_ scope: String) -> some View {
        let required = browser && CloudflareConnection.required.contains(scope)
        let title = label(scope) + (required ? L10n.text(" (required)") : "")
        return Toggle(title, isOn: Binding(get: { draft.scopes.contains(scope) }, set: { enabled in
            var selected = Set(draft.scopes)
            if enabled { selected.insert(scope) } else { selected.remove(scope) }
            draft.scopeText = CloudflareConnection.permissions.filter(selected.contains).joined(separator:", ")
        })).toggleStyle(.switch).disabled(required).help(scope)
            .accessibilityIdentifier("cloudflare-permission-" + scope)
    }

    private func label(_ scope: String) -> String {
        switch scope {
        case "zone.read": L10n.text("Read zones")
        case "dns.read": L10n.text("Read DNS records")
        case "account.read": L10n.text("Read account settings")
        case "settings.read": L10n.text("Read zone settings")
        case "ssl.read": L10n.text("Read certificates")
        case "analytics.read": L10n.text("Read analytics")
        case "workers.read": L10n.text("Read Workers")
        case "pages.read": L10n.text("Read Pages projects")
        case "r2.read": L10n.text("Read R2 buckets")
        case "dns.write": L10n.text("Change DNS records")
        case "cache.purge": L10n.text("Clear cached URLs")
        default: scope
        }
    }
}

extension ComponentAccountDraft {
    mutating func selectCloudflareMethod(_ value: String) {
        method = value
        scopeText = value == "oauth" ? "account.read, zone.read" : "zone.read"
        limited = false
        endpoint = ""
        privateNetwork = false
    }
}
