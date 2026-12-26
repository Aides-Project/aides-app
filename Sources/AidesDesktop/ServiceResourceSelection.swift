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
        if profile == "zoom" || profile == "zoomagent" { return "me" }
        if profile == "oauth.v2." + entry { return entry }
        if ["reader","readwise","readwiseagent"].contains(profile) { return "library" }
        return nil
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
        return !resources.isEmpty || resourceOperations.isDisjoint(with:selected)
    }

    func validID(_ id: String) -> Bool {
        guard (1...512).contains(id.utf8.count), id == id.trimmed, !id.contains("://"),
              !id.contains(where: \.isNewline), id.rangeOfCharacter(from:.controlCharacters) == nil
        else { return false }
        if let fixed { return id == fixed }
        switch profile {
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

    var help: String {
        switch profile {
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
        if service.profile == "immich" {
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
                update($0.components(separatedBy:"\n"))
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
