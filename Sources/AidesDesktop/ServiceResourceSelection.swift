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

    var homeAssistant: Bool { entry == "homeassistant" && profile == entry }

    /// This is only a prerequisite for displaying a review. The host still
    /// checks the binding, the live Assist entity and each operation.
    func offersLightControl(_ account: ComponentJSON?) -> Bool {
        guard homeAssistant, let account, accepts(account) else { return false }
        let required: Set<String> = ["devices", "light"]
        guard required.isSubset(of: permitted(account)), required.isSubset(of: resourceOperations) else { return false }
        return required.allSatisfy { id in
            operations.contains { operation in
                operation.fieldID == id && operation.text("connection") == entry &&
                    operation["execution"]?.text("adapter") == "host" &&
                    operation["execution"]?["profile"]?.fieldID == entry
            }
        }
    }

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

    var singleResource: Bool { isAirtable || ["stripe","hubspot","shopify"].contains(profile) }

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
        case "blogger": list = "blogs"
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

    func valid(_ binding: ComponentJSON, account: ComponentJSON?, mastodonResource: String? = nil) -> Bool {
        let selected = Set(binding.strings("operations"))
        guard !selected.isEmpty, selected.isSubset(of:permitted(account)),
              binding.text("connection") == (account?.fieldID ?? ""),
              binding.text("entry") == entry, binding.text("installation") == installation,
              account.map(accepts) ?? true else { return false }
        if uploadSource { return ServiceUploadSelection.resource(binding) != nil }
        let resources = binding.strings("resources")
        guard !singleResource || resources.count == 1,
              resources.count == binding.items("resources").count, Set(resources).count == resources.count,
              resources.allSatisfy(validID) else { return false }
        if profile == "mastodon" || entry == "mastodon" {
            guard profile == entry, let mastodonResource, account != nil else { return false }
            return resources == [mastodonResource]
        }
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
        case "mastodon":
            let prefix = "mastodon."
            let subject = id.dropFirst(prefix.count)
            guard id.hasPrefix(prefix), let split = subject.lastIndex(of:"."),
                  subject[subject.index(after:split)...].wholeMatch(of: /[1-9][0-9]{0,19}/) != nil else { return false }
            return MastodonSignIn.accepts("https://" + subject[..<split])
        case "blogger": return id.wholeMatch(of: /[1-9][0-9]{0,19}/) != nil
        case "trello": return id.wholeMatch(of: /trello\.[0-9a-f]{24}\.[0-9a-f]{24}/) != nil
        case "jira","confluence":
            let fields = id.components(separatedBy:".")
            return fields.count == (profile == "jira" ? 3 : 4) && fields[0] == profile &&
                UUID(uuidString:fields[1])?.uuidString.lowercased() == fields[1] &&
                fields.dropFirst(2).allSatisfy(Self.numeric)
        case "miro": return id.wholeMatch(of: /miro\.[1-9][0-9]{0,23}\.[A-Za-z0-9_-]{1,64}={0,2}/) != nil
        case "feishu","lark":
            let fields = id.components(separatedBy:".")
            return fields.count == 3 && fields[0] == profile &&
                fields.dropFirst().allSatisfy { $0.wholeMatch(of: /[A-Za-z0-9_-]{1,128}/) != nil }
        case "stripe": return id.wholeMatch(of: /acct_[A-Za-z0-9]{1,128}/) != nil
        case "shopify": return id.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.myshopify\.com/) != nil
        case "hubspot": return id.wholeMatch(of: /[1-9][0-9]{0,18}/) != nil
        case "sentry": return Self.validSentry(id)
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

    private static func numeric(_ value: String) -> Bool {
        guard let number = Int64(value), number > 0 else { return false }
        return String(number) == value
    }

    /// Accept only complete project, repository or pinned deployment mappings.
    private static func validSentry(_ id: String) -> Bool {
        let parts = id.components(separatedBy:"/")
        guard [3,5,9].contains(parts.count), numeric(parts[0]), numeric(parts[1]),
              parts[2].wholeMatch(of: /[a-zA-Z0-9_-]{1,64}/) != nil, parts[2] != "None" else { return false }
        if parts.count == 3 { return true }
        guard parts[3].wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9-]{0,38}/) != nil,
              parts[4].wholeMatch(of: /[a-zA-Z0-9_.-]{1,100}/) != nil, ![".",".."].contains(parts[4]) else { return false }
        if parts.count == 5 { return true }
        return parts[5...6].allSatisfy { $0.wholeMatch(of: /[a-z0-9][a-z0-9_-]{0,99}/) != nil } &&
            parts[7].wholeMatch(of: /dpl_[a-zA-Z0-9]{1,96}/) != nil && parts[8].wholeMatch(of: /[a-f0-9]{40}/) != nil
    }

    /// Search Console treats this as an opaque identifier. Preserve exact
    /// scheme, case, path and trailing slash. Never open it as a link.
    private static func validSite(_ site: String) -> Bool {
        let domain = site.hasPrefix("sc-domain:")
        let input = domain ? "https://" + String(site.dropFirst("sc-domain:".count)) : site
        guard !input.contains("%"), let parts = URLComponents(string:input, encodingInvalidCharacters:false),
              let scheme = parts.scheme, ["http","https"].contains(scheme), let host = parts.host,
              parts.port == nil, parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              input == scheme + "://" + host + parts.path, !domain || parts.path.isEmpty,
              host.utf8.count <= 253, !host.lowercased().hasSuffix(".localhost"),
              host.wholeMatch(of: /[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+/) != nil,
              host.split(separator:".").last?.contains(where:\.isLetter) == true else { return false }
        return !parts.path.contains("//") && !parts.path.contains(";") && !parts.path.contains("\\") &&
            !parts.path.split(separator:"/").contains { $0 == "." || $0 == ".." }
    }

    var help: String {
        switch profile {
        case "xero":
            ccText("To add a company, enable Organisations and save. Open Xero in this Area, load organisations and review access for a demo company. Removing an ID here only affects this Area.",
                   "要添加公司，请启用组织列表并保存。在此领域打开 Xero，载入组织列表并为演示公司复核权限。在此移除租户 ID 仅影响当前领域。")
        case "ga4", "ga4agent":
            ccText("Enter the account ID and GA4 property ID separated by a slash, such as 123/456. Use the property list to find them.",
                   "请用斜杠分隔账户 ID 和 GA4 属性 ID，例如 123/456。可从属性列表中获取。")
        case "searchconsole", "searchconsoleagent":
            ccText("Copy the exact site identifier from Search Console, such as sc-domain:example.org or https://example.org/News/. Keep the original prefix and trailing slash.",
                   "请照原样复制 Search Console 站点标识，例如 sc-domain:example.org 或 https://example.org/News/。保留原前缀和末尾斜杠。")
        case "asana":
            ccText("Enter the workspace and project IDs as asana.123.456.", "按 asana.123.456 格式输入工作区和项目 ID。")
        case "trello":
            ccText("Use trello.WORKSPACE_ID.BOARD_ID with two lowercase 24-digit hexadecimal IDs.",
                   "按 trello.工作区ID.看板ID 填写，两个 ID 都是 24 位小写十六进制数。")
        case "jira": ccText("Use jira.CLOUD_UUID.PROJECT_ID.", "按 jira.云端UUID.项目数字ID 填写。")
        case "confluence": ccText("Use confluence.CLOUD_UUID.SPACE_ID.ROOT_PAGE_ID.", "按 confluence.云端UUID.空间ID.根页面ID 填写。")
        case "miro": ccText("Use miro.TEAM_ID.BOARD_ID and keep any final equals sign.", "按 miro.团队ID.看板ID 填写，保留末尾的等号。")
        case "feishu","lark":
            ccText("Use " + profile + ".TENANT_KEY.FOLDER_TOKEN for the selected region.",
                   "按 " + profile + ".租户密钥.文件夹标识 填写，须与所选区域一致。")
        case "blogger": ccText("Copy each numeric blog ID from the blog list.", "从博客列表复制每个博客的数字 ID。")
        case "stripe": ccText("Enter the connected sandbox account ID, such as acct_Demo.", "输入已连接的沙箱账户 ID，例如 acct_Demo。")
        case "shopify": ccText("Enter only the approved store domain ending in .myshopify.com.", "仅填写已获准的店铺域名，以 .myshopify.com 结尾。")
        case "hubspot": ccText("Enter the numeric portal ID of the connected HubSpot account.", "填写已连接 HubSpot 账户的数字门户 ID。")
        case "sentry":
            ccText("Use ORG_ID/PROJECT_ID/ENVIRONMENT. For external links append /OWNER/REPO, then optionally /TEAM/PROJECT/DEPLOYMENT_ID/COMMIT_SHA.",
                   "按 组织ID/项目ID/环境 填写。需要外链时追加 /所有者/仓库，还可追加 /团队/项目/部署ID/提交摘要。")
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

    /// Restore the exact optional array without reviving any file access
    /// or actions that the binding page cleared while the IDs were edited.
    var revertResources: () -> Void {
        let previous = value["resources"], owner = resourceOwner
        return {
            guard owner == resourceOwner, previous != value["resources"] else { return }
            value = value.updating("resources", previous)
        }
    }

    private var resourceOwner: [String] {
        ["area", "installation", "entry", "connection", "id"].map { value.text($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            control
            validation
        }
        .id(resourceOwner)
    }

    @ViewBuilder private var control: some View {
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
        } else if service.profile == "xero" {
            ForEach(selection, id: \.self) { tenant in
                HStack {
                    Text(verbatim:tenant).desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
                    Spacer()
                    Button(ccText("Remove","移除")) { update(selection.filter { $0 != tenant }) }
                        .buttonStyle(.desktopFlat)
                        .accessibilityHint(Text(verbatim:tenant))
                }
            }
            Text(verbatim:service.help).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal:false,vertical:true)
        } else if service.profile == "immich" {
            DesktopEditableField(L10n.text("Immich user and album IDs"), text: Binding(
                get: { selection.joined(separator: ", ") }, set: { update([$0]) }
            ), kind: .multiline, lines: 2...5, onRevert: revertResources)
            .accessibilityIdentifier("immich-album")
            Text(verbatim:hint ?? service.help).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
        } else if service.uploadSource {
            let paperless = service.profile == "paperless"
            let title = paperless ? L10n.text("Paperless category tag ID") : L10n.text("WordPress user ID")
            DesktopEditableField(title, text: Binding(
                get: { selection.joined(separator: ", ") }, set: { update([$0]) }
            ), onRevert: revertResources)
            .accessibilityIdentifier(paperless ? "paperless-tag" : "wordpress-user")
            Text(verbatim:hint ?? service.help).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
        } else if let fixed = service.fixed {
            Toggle(isOn:Binding(get:{ selection == [fixed] },set:{ update($0 ? [fixed] : []) })) {
                Text(fixed == "library" ? L10n.text("Use this account’s library") : L10n.text("Use this service with the selected account"))
                Text(verbatim:fixed).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }.toggleStyle(.switch)
        } else if service.singleResource && !service.isAirtable {
            DesktopEditableField(ccText("Resource identifier", "资源标识"), text: Binding(
                get: { selection.joined(separator: " ") }, set: { update($0.isEmpty ? [] : [$0]) }
            ), onRevert: revertResources)
            .accessibilityIdentifier("service-resource-" + service.entry)
            Text(verbatim:hint ?? service.help).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
        } else if service.isAirtable {
            DesktopEditableField(L10n.text("Airtable view and fields"), text: Binding(
                get: { selection.joined(separator: " ") }, set: { update($0.isEmpty ? [] : [$0]) }
            ), placeholder: "app…/tbl…/viw…/fld…", onRevert: revertResources)
            Text(verbatim:service.help).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal:false,vertical:true)
        } else {
            DesktopEditableField(L10n.text("Resource identifiers, one per line"), text: Binding(
                get: { selection.joined(separator: "\n") },
                set: { update($0.isEmpty ? [] : $0.components(separatedBy: "\n")) }
            ), kind: .multiline, lines: 2...6, onRevert: revertResources)
            if service.homeAssistant {
                HomeLightResourceHelp()
            } else {
                Text(verbatim:hint ?? service.help).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var validation: some View {
        if (service.uploadSource && selection.count > 1) || !selection.allSatisfy(service.validID) || Set(selection).count != selection.count ||
            (service.singleResource && selection.count > 1) {
            Text(L10n.text("Check for empty or repeated IDs, extra spaces and invalid formats."))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        } else if selection.isEmpty && !service.resourceOperations.isDisjoint(with:value.strings("operations")) {
            Text(L10n.text("Choose a resource for the selected actions."))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        }
    }
}
