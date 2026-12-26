import AidesCore
import Foundation
import SwiftUI

/// The authenticated catalog supplies the operation ceiling. Retain local and
/// anonymous operations when the optional service account is disconnected.
struct ServiceResourceSelection {
    let entry: String
    let installation: String
    let profile: String
    let origin: String?
    let operations: [ComponentJSON]
    let resourceOperations: Set<String>
    private let searchConsoleSite: Bool

    init?(connector: ComponentJSON?, entry: String, installation: String) {
        guard let connector else { return nil }
        let operations = connector.items("operations")
        let profiles = Set(operations.compactMap { op -> String? in
            guard let execution = op["execution"], execution.text("adapter") == "host",
                  let profile = execution["profile"]?["id"]?.stringValue,
                  HostCapability.isEcosystemProfile(profile) else { return nil }
            return profile
        })
        guard let profile = profiles.sorted().first else { return nil }
        if entry == "xero" || profiles.contains("xero") {
            guard entry == "xero", profiles == ["xero"],
                  connector.items("connections").count == 1,
                  connector.items("connections").first?.text("origin") == XeroAppLink.origin else { return nil }
        }
        self.entry = entry
        self.installation = installation
        self.profile = profiles.count == 1 ? profile : entry
        self.origin = connector.items("connections").first { $0.fieldID == entry }?.text("origin")
        self.operations = operations
        let slots = Set(connector.items("resources").filter {
            $0.text("type") == "resource" || ($0.text("type") == "directory" &&
                ((profile == "paperless" && $0.fieldID == "tag") ||
                    (profile == "immich" && $0.fieldID == "album") ||
                    ((["wordpress","canva"].contains(profile) || GoogleOfficeFile(rawValue:profile)?.agent == false) && $0.fieldID == "service")))
        }.map(\.fieldID))
        searchConsoleSite = ["searchconsole", "searchconsoleagent"].contains(entry) && profiles == [entry] &&
            slots == ["site"] && connector.items("resources").count == 1 &&
            operations.contains { $0.text("connection") == entry && $0.strings("resources") == ["site"] &&
                $0["execution"]?["profile"]?.fieldID == entry }
        resourceOperations = Set(operations.filter { !slots.isDisjoint(with:$0.strings("resources")) }.map(\.fieldID))
    }

    func accepts(_ account: ComponentJSON) -> Bool {
        guard let origin, account.text("installation") == installation,
              account.text("entry") == entry, account.text("declaration") == entry,
              account.text("origin") == origin, UUID(uuidString:account.fieldID) != nil,
              account.text("method") == (ComponentServiceSource.source(entry)?.method ?? "oauth"),
              account["serviceOperations"]?.arrayValue != nil else { return false }
        return !account.strings("serviceOperations").isEmpty
    }

    var uploadSource: Bool { ServiceUploadSelection.handles(profile) }

    var fileOperations: Set<String> {
        profile == "immich" ? ImmichSelection.transfers : ServiceUploadSelection.transfer
    }

    func permitted(_ account: ComponentJSON?) -> Set<String> {
        if uploadSource { return ServiceUploadSelection.permitted(self,account:account) }
        let approved: Set<String>
        if let account, accepts(account) { approved = Set(account.strings("serviceOperations")) }
        else { approved = [] }
        return Set(operations.filter { op in
            op["connection"] == nil || (op.text("connection") == entry && approved.contains(op.fieldID))
        }.map(\.fieldID))
    }

    var unscopedCreation: Set<String> {
        guard !entry.hasSuffix("agent"), !resourceOperations.contains("create") else { return [] }
        return ["create"]
    }

    var isAirtable: Bool { profile == "airtable" || profile == "airtableagent" }

    var fixed: String? {
        if ["telegram", "discord"].contains(profile), profile == entry { return entry }
        if profile == "zoom" || profile == "zoomagent" { return "me" }
        if profile == "oauth.v2." + entry { return entry }
        if ["reader","readwise","readwiseagent"].contains(profile) { return "library" }
        return nil
    }

    /// Discovery is an explicit reduction of the selected actions. Do not
    /// add a list operation that the user has already turned off.
    func discoveryOnly(_ binding: ComponentJSON, account: ComponentJSON?) -> String? {
        let list: String
        switch profile {
        case "xero": list = "organisations"
        case "ga4": list = "properties"
        case "searchconsole": list = "sites"
        default: return nil
        }
        let selected = Set(binding.strings("operations"))
        guard entry == profile, let account, accepts(account), binding.text("connection") == account.fieldID,
              binding.items("resources").isEmpty, selected.contains(list), permitted(account).contains(list),
              !resourceOperations.contains(list), !resourceOperations.isDisjoint(with: selected) else { return nil }
        return list
    }

    func switching(_ binding: ComponentJSON, to id: String) -> ComponentJSON {
        guard id != binding.text("connection") else { return binding }
        let keep: Set<String> = GoogleOfficeFile(rawValue:entry) == nil
            ? permitted(nil).intersection(binding.strings("operations")) : []
        return binding.updating("connection",id.isEmpty ? nil : .string(id))
            .updating("resources",.array([])).updating("operations",.array(keep.sorted().map(ComponentJSON.string)))
            .updating("eligible",.bool(false))
    }

    func valid(_ binding: ComponentJSON, account: ComponentJSON?) -> Bool {
        let selected = Set(binding.strings("operations"))
        guard !selected.isEmpty, selected.isSubset(of:permitted(account)),
              binding.text("connection") == (account?.fieldID ?? ""),
              binding.text("entry") == entry, binding.text("installation") == installation,
              account.map(accepts) ?? true else { return false }
        if uploadSource { return ServiceUploadSelection.resource(binding) != nil }
        let resources = binding.strings("resources")
        guard !isAirtable || resources.count == 1,
              resources.count == binding.items("resources").count, Set(resources).count == resources.count,
              resources.allSatisfy(validID) else { return false }
        if let metrics = healthMetrics(selected) {
            return !metrics.isEmpty && metrics == Set(resources)
        }
        return !resources.isEmpty || resourceOperations.isDisjoint(with:selected)
    }

    func healthMetrics(_ selected: Set<String>) -> Set<String>? {
        let resources: [String:String]
        switch profile {
        case "googlehealth": resources = ["googlesleep":"sleep", "exercise":"activity", "weight":"weight"]
        case "polar": resources = ["sleep":"sleep", "training":"training"]
        default: return nil
        }
        return Set(selected.compactMap { resources[$0] })
    }

    func validID(_ id: String) -> Bool {
        guard (1...512).contains(id.utf8.count), id == id.trimmed,
              !id.contains(where: \.isNewline), id.rangeOfCharacter(from:.controlCharacters) == nil
        else { return false }
        if searchConsoleSite { return Self.validSite(id) }
        guard !id.contains("://") else { return false }
        if let fixed { return id == fixed }
        switch profile {
        case "xero":
            return UUID(uuidString: id)?.uuidString.lowercased() == id && id != "00000000-0000-0000-0000-000000000000"
        case "searchconsole", "searchconsoleagent": return false
        case "ga4", "ga4agent": return id.wholeMatch(of: #/[1-9][0-9]{0,18}/[1-9][0-9]{0,18}/#) != nil
        case "asana": return id.wholeMatch(of: /asana\.[1-9][0-9]{0,23}\.[1-9][0-9]{0,23}/) != nil
        case "googlehealth": return ["sleep", "activity", "weight"].contains(id)
        case "polar": return ["sleep", "training"].contains(id)
        case "paperless","wordpress","immich": return ServiceUploadSelection.validID(id,entry:profile)
        case "zotero": return id.wholeMatch(of: #/(users|groups)/[1-9][0-9]*/#) != nil
        case "todoist": return id.wholeMatch(of: /[a-zA-Z0-9_-]{1,128}/) != nil
        case "linear":
            let parts = id.components(separatedBy:"/")
            return parts.count == 2 && parts.allSatisfy { UUID(uuidString:$0) != nil }
        case "linearagent": return UUID(uuidString:id) != nil
        case "airtable","airtableagent":
            let parts = id.components(separatedBy:"/")
            guard (4...11).contains(parts.count), Set(parts).count == parts.count,
                  parts[0].hasPrefix("app"), parts[1].hasPrefix("tbl"), parts[2].hasPrefix("viw"),
                  parts.dropFirst(3).allSatisfy({ $0.hasPrefix("fld") }) else { return false }
            return parts.allSatisfy { $0.wholeMatch(of:/[a-z]{3}[a-zA-Z0-9]{14}/) != nil }
        case "raindrop": return id.wholeMatch(of: /[1-9][0-9]*/) != nil
        case "sec": return id.wholeMatch(of: /[0-9]{1,10}/) != nil
        case "homehistory": return id.wholeMatch(of: /sensor\.[a-z0-9_]{1,80}/) != nil
        default: return true
        }
    }

    /// Search Console uses an exact site identifier. Never navigate to it or
    /// normalize the scheme, port, path, case or trailing slash before saving.
    private static func validSite(_ site: String) -> Bool {
        if site.hasPrefix("sc-domain:") {
            let host = String(site.dropFirst("sc-domain:".count))
            return host.utf8.count <= 253 &&
                host.wholeMatch(of: /[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+/) != nil
        }
        guard let parts = URLComponents(string: site, encodingInvalidCharacters: false),
              ["https", "http"].contains(parts.scheme), parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 443), !site.contains("\\") else { return false }
        return true
    }

    var help: String {
        switch profile {
        case "xero":
            ccText("Copy each connected organisation’s lowercase tenant ID from Organisations. To stop using an organisation in this Area, remove its ID.",
                   "从组织列表复制已连接组织的小写租户 ID。要在此领域停用某个组织，请移除其 ID。")
        case "ga4", "ga4agent":
            ccText("Enter the account ID and GA4 property ID separated by a slash, such as 123/456. Use the property list to find them.",
                   "请用斜杠分隔账户 ID 和 GA4 属性 ID，例如 123/456。可从属性列表中获取。")
        case "searchconsole", "searchconsoleagent":
            ccText("Copy the exact site identifier from Search Console, such as sc-domain:example.org or https://example.org/News/. Keep the original prefix and trailing slash.",
                   "请照原样复制 Search Console 站点标识，例如 sc-domain:example.org 或 https://example.org/News/。保留原前缀和末尾斜杠。")
        case "asana":
            ccText("Enter the workspace and project IDs as asana.123.456.", "按 asana.123.456 格式输入工作区和项目 ID。")
        case "immich": L10n.text("Enter the Immich user ID and album ID separated by a slash. To add photos to a different album, append a slash and its ID. Use lowercase UUIDs. Changing IDs clears file access.")
        case "wordpress": L10n.text("Enter the numeric ID of the signed-in WordPress user. Changing the ID clears file access.")
        case "paperless": L10n.text("Enter one numeric tag ID from Paperless. Changing the tag clears file access for this connection.")
        case "zotero": L10n.text("Enter a library ID such as users/123 or groups/456.")
        case "todoist": L10n.text("Enter the ID of each Todoist project you want to use, including destinations for moves.")
        case "linear": L10n.text("Pair each organization ID with its team ID, separated by a slash.")
        case "linearagent": L10n.text("Enter team IDs for this separate agent connection.")
        case "airtable","airtableagent":
            L10n.text("Copy the base, table and view IDs from the Airtable view address. Append one to eight distinct field IDs from the field menus. Separate IDs with slashes.")
        case "homeassistant": L10n.text("Enter one room per line, for example Study|light.desk=Desk|sensor.study=Temperature. Use exact entity IDs and names.")
        case "raindrop": L10n.text("Copy each private collection’s numeric ID from its Raindrop address. Include both collections for moves.")
        case "sec": L10n.text("For the latest filings widget, enter the company’s numeric CIK from SEC EDGAR.")
        case "homehistory": L10n.text("Enter sensor IDs such as sensor.study_temperature.")
        default: L10n.text("Copy the resource IDs from the service. Keep their original case and leave out links and credentials.")
        }
    }
}

struct ServiceResourceEditor: View {
    let service: ServiceResourceSelection
    let hint: String?
    @Binding var value: ComponentJSON

    private var selection: [String] { value.strings("resources") }
    private func update(_ ids: [String]) {
        value = value.updating("resources",.array(ids.map(ComponentJSON.string))).updating("eligible",.bool(false))
    }

    var body: some View {
        if let metrics = service.healthMetrics(Set(value.strings("operations"))) {
            VStack(alignment: .leading, spacing: 6) {
                Text(ccText("Allow these health metrics in this Area", "允许在此领域显示以下健康指标"))
                    .desktopUIFont(.callout, weight: .medium)
                ForEach(metrics.union(selection).sorted(), id: \.self) { metric in
                    Toggle(GroupSourceConsent.label(metric, entry: service.entry) ?? metric, isOn: Binding(
                        get: { selection.contains(metric) },
                        set: { enabled in
                            var next = Set(selection)
                            if enabled && metrics.contains(metric) { next.insert(metric) } else { next.remove(metric) }
                            update(next.sorted())
                        }))
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("health-resource-" + service.entry + "-" + metric)
                }
                if Set(selection) != metrics || metrics.isEmpty {
                    Text(ccText("Choose health actions and allow only their matching metrics. Remove any metrics you no longer use.",
                                "请选择健康操作并仅允许对应指标，取消不再使用的指标。"))
                        .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                }
            }
        } else if service.profile == "immich" {
            TextField("",text:Binding(get:{ selection.joined(separator:", ") },set:{ update([$0]) }),
                      axis:.vertical).lineLimit(2...5)
                .desktopInput(.multiline,label:L10n.text("Immich user and album IDs"))
                .accessibilityIdentifier("immich-album")
            Text(verbatim:hint ?? service.help).desktopUIFont(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
        } else if service.uploadSource {
            TextField("",text:Binding(get:{ selection.joined(separator:", ") },set:{ update([$0]) }))
                .desktopInput(label:service.profile == "paperless" ? L10n.text("Paperless category tag ID") : L10n.text("WordPress user ID"))
                .accessibilityIdentifier(service.profile == "paperless" ? "paperless-tag" : "wordpress-user")
            Text(verbatim:hint ?? service.help).desktopUIFont(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
        } else if let fixed = service.fixed {
            Toggle(isOn:Binding(get:{ selection == [fixed] },set:{ update($0 ? [fixed] : []) })) {
                Text(fixed == "library" ? L10n.text("Use this account’s library") : L10n.text("Use this service with the selected account"))
                Text(verbatim:fixed).desktopUIFont(.caption).foregroundStyle(.secondary)
            }.toggleStyle(.switch)
        } else if service.isAirtable {
            TextField("",text:Binding(get:{ selection.joined(separator:" ") },set:{ update($0.isEmpty ? [] : [$0]) }),
                      prompt:Text(verbatim:"app…/tbl…/viw…/fld…"))
                .desktopInput(label:L10n.text("Airtable view and fields"))
            Text(verbatim:service.help).desktopUIFont(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal:false,vertical:true)
        } else {
            TextField("",text:Binding(get:{ selection.joined(separator:"\n") },set:{
                update($0.isEmpty ? [] : $0.components(separatedBy:"\n"))
            }),axis:.vertical).lineLimit(2...6).desktopInput(.multiline,label:L10n.text("Resource identifiers, one per line"))
            Text(verbatim:hint ?? service.help).desktopUIFont(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
        }
        if (service.uploadSource && selection.count != 1) || !selection.allSatisfy(service.validID) || Set(selection).count != selection.count ||
            (service.isAirtable && selection.count > 1) {
            Text(L10n.text("Check for empty or repeated IDs, extra spaces and invalid formats."))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        } else if selection.isEmpty && !service.resourceOperations.isDisjoint(with:value.strings("operations")) {
            Text(L10n.text("Choose a resource for the selected actions."))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        }
    }
}
