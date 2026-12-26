import AidesCore
import SwiftUI

enum CloudflareBinding {
    enum Target: String {
        case account, zone, worker, pages, r2

        init?(resources: [String]) {
            guard resources.count == 1 else { return nil }
            let parts = resources[0].components(separatedBy:"/")
            guard CloudflareConnection.validID(parts[0]) else { return nil }
            switch parts.count {
            case 1: self = .account
            case 2 where CloudflareConnection.validID(parts[1]): self = .zone
            case 3:
                guard let type = Target(rawValue:parts[1]), [.worker,.pages,.r2].contains(type),
                      parts[2].wholeMatch(of: /[A-Za-z0-9_-]{1,128}/) != nil else { return nil }
                self = type
            default: return nil
            }
        }

        func requires(_ operation: String) -> Set<String>? {
            switch (self,operation) {
            case (.account,"status"): []
            case (.account,"zones"), (.zone,"zone"): ["zone.read"]
            case (.zone,"settings"): ["zone.read","settings.read"]
            case (.zone,"certificates"): ["zone.read","ssl.read"]
            case (.zone,"dns"): ["zone.read","dns.read"]
            case (.zone,"dnscreate"), (.zone,"dnsupdate"), (.zone,"dnsdelete"): ["zone.read","dns.read","dns.write"]
            case (.zone,"purge"): ["zone.read","cache.purge"]
            case (.zone,"traffic"), (.zone,"security"), (.zone,"refresh"): ["zone.read","analytics.read"]
            case (.worker,"workerstats"), (.worker,"refresh"): ["account.read","analytics.read"]
            case (.account,"workers"), (.worker,"versions"), (.worker,"deployments"): ["account.read","workers.read"]
            case (.account,"pages"), (.pages,"pagedeployments"): ["account.read","pages.read"]
            case (.account,"buckets"): ["account.read","r2.read"]
            case (.r2,"usage"): ["account.read","r2.read","analytics.read"]
            default: nil
            }
        }
    }

    static func declared(_ operation: ComponentJSON) -> Bool {
        guard operation.text("connection") == CloudflareConnection.entry, let route = operation["execution"],
              route.text("adapter") == "host", route["version"]?.intValue == 1 else { return false }
        if operation.fieldID == "status" {
            return route.text("capability") == "account" && route.text("action") == "status"
        }
        guard route["profile"]?.fieldID == CloudflareConnection.entry else { return false }
        let action = route.text("action")
        if operation.fieldID == "refresh" { return route.text("capability") == "sync" && action == "refresh" }
        guard route.text("capability") == "service" else { return false }
        switch operation.fieldID {
        case "dnscreate": return action == "create"
        case "dnsupdate","purge": return action == "update"
        case "dnsdelete": return action == "delete"
        case "zones","zone","settings","certificates","dns","traffic","security","workerstats","workers",
             "versions","deployments","pages","pagedeployments","buckets","usage": return action == "read"
        default: return false
        }
    }

    static func permitted(_ definition: ComponentJSON?, binding: ComponentJSON,
                          account: ComponentJSON?, official: Bool) -> Set<String> {
        guard let account, account["id"] == binding["connection"], binding.text("entry") == CloudflareConnection.entry,
              CloudflareConnection.account(account,installation:binding.text("installation"),official:official),
              let definition, CloudflareConnection.matches(definition.items("connections")),
              binding.items("resources").count == 1, let target = Target(resources:binding.strings("resources"))
        else { return [] }
        let scopes = Set(account.strings("scopes"))
        return Set(definition.items("operations").filter { operation in
            guard declared(operation), let needed = target.requires(operation.fieldID) else { return false }
            return needed.isSubset(of:scopes)
        }.map(\.fieldID))
    }
}

extension BindingDraft {
    mutating func selectCloudflareAccount(_ id: String) {
        guard value.text("connection") != id else { return }
        value = value.updating("connection",id.isEmpty ? nil : .string(id))
        selectCloudflareResource("")
    }

    mutating func selectCloudflareResource(_ target: String) {
        value = value.updating("resources",.array(target.isEmpty ? [] : [.string(target)]))
            .updating("operations",.array([])).updating("eligible",.bool(false))
    }
}

struct CloudflareResource: View {
    let account: ComponentJSON
    @Binding var draft: BindingDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let resource = Binding<String>(get: { draft.value.strings("resources").joined(separator: ", ") },
                                           set: { draft.selectCloudflareResource($0) })
            DesktopEditableField(L10n.text("Cloudflare resource"), text: resource, onRevert: { [old = draft] in
                draft.revertResourceEdit(to: old)
            })
            Text(L10n.text("Enter Account ID to list zones or Account ID/Zone ID for one zone. Use 32 lowercase hexadecimal characters for each ID. The host checks ownership when reading the resource."))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            if account.text("method") == "oauth" {
                Text(L10n.text("Cloudflare OAuth is read-only. DNS records require DNS Read."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            } else if account.strings("scopes").contains("account.read") {
                Text(L10n.text("For a specific resource, use Account ID/worker/name, Account ID/pages/name or Account ID/r2/name."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            }
            if CloudflareBinding.Target(resources:draft.value.strings("resources")) == nil {
                Text(L10n.text("Choose one Cloudflare resource for this binding."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
        }
    }
}
