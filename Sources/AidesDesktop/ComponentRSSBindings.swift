import AidesCore
import SwiftUI

enum RSSBinding {
    static func matches(_ definition: ComponentJSON?) -> Bool {
        definition?.items("operations").contains { op in
            guard op.fieldID == "cached", let execution = op["execution"] else { return false }
            return execution.text("adapter") == "host" && execution["version"] == .number(1) &&
                execution.text("capability") == "service" && execution.text("action") == "read" &&
                execution["profile"]?.fieldID == "rss"
        } == true
    }

    // Syntax only. The host independently checks credentials, the endpoint,
    // DNS answers and the actual peer, including on scheduled refresh.
    static func source(_ binding: ComponentJSON) -> String? {
        guard binding.items("resources").count == 1, let raw = binding.strings("resources").first,
              raw.utf8.count <= 512, ComponentDestination(raw) != nil,
              let parts = URLComponents(string:raw,encodingInvalidCharacters:false),
              parts.scheme == "https", parts.fragment == nil else { return nil }
        let allowed = ["feed","format","category","tag","id","lang","channel_id","playlist_id","type"]
        let query = parts.queryItems ?? []
        guard query.count <= 4, Set(query.map(\.name)).count == query.count,
              query.allSatisfy({ allowed.contains($0.name) &&
                  $0.value?.wholeMatch(of:/[a-zA-Z0-9_.-]{1,80}/) != nil }) else { return nil }
        return raw
    }
}

extension BindingDraft {
    mutating func selectRSS(_ raw: String) {
        let resources = raw.isEmpty ? [] : [ComponentJSON.string(raw)]
        guard resources != value.items("resources") else { return }
        value = value.updating("resources",.array(resources)).updating("eligible",.bool(false))
            .updating("operations",.array([]))
    }
}

struct RSSBindingPicker: View {
    @Binding var draft: BindingDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let url = Binding<String>(get: { draft.value.strings("resources").joined(separator: " ") },
                                      set: { draft.selectRSS($0) })
            DesktopEditableField(L10n.text("Public RSS or Atom URL"), text: url,
                                 placeholder: "https://example.org/feed.xml", onRevert: { [old = draft] in
                draft.revertResourceEdit(to: old)
            })
                .accessibilityIdentifier("rss-feed-url")
            Text(draft.sourceDefaults == nil
                ? L10n.text("Use one public HTTPS feed per connector. Changing the URL clears operation and cloud permissions.")
                : ccText("Use one public HTTPS feed. Check the requested actions before saving. Changing the URL clears cloud access.",
                         "填写一个公开的 HTTPS 订阅地址。保存前请核对所请求的操作。更改地址会清除云端访问权限。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if !draft.value.items("resources").isEmpty && RSSBinding.source(draft.value) == nil {
                Text(L10n.text("Enter a direct HTTPS URL without credentials, private addresses, tracking parameters or fragments."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
            Text(L10n.text("For reading history, choose a dataset and allow reading and saving marks. Enable background refresh separately in Automations."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
    }
}

struct RSSRemoval: Identifiable {
    let id = UUID()
    let source: String
    let revision: Int
    let fields: ComponentClient.Payload
    let erase: ComponentJSON?
    let datasetName: String?
    let area: UUID
    let label: String

    @MainActor init?(client: ComponentClient, connector: ComponentJSON, datasetRevision: Int? = nil) {
        guard let revision = client.revision, let workspace = client.catalog?["workspaceID"],
              let area = client.area, client.project == nil, client.areaEnabled,
              client.bindings.contains(connector), connector.text("kind") == "connector",
              let item = client.installations.first(where: { $0["id"] == connector["installation"] }),
              RSSBinding.matches(item["connectors"]?[connector.text("entry")]),
              let generation = item["generation"], let version = connector["version"],
              let source = RSSBinding.source(connector) else { return nil }
        self.area = area
        self.label = item.trustedPackageLabel
        self.revision = revision
        self.source = source
        fields = ["workspaceID":workspace, "area":.string(connector.text("area")),
                  "installation":.string(item.fieldID), "generation":generation,
                  "binding":.string(connector.fieldID), "version":version, "source":.string(source)]
        if connector.flag("enabled"), connector.items("projects").isEmpty,
           let slot = connector["slots"]?["reading"], slot.strings("permissions").contains("manage"),
           let dataset = client.datasets.first(where: { $0["id"] == slot["dataset"] }),
           dataset["manager"] == item["id"], let current = datasetRevision ?? dataset["revision"]?.intValue,
           Set(connector.strings("operations")).isSuperset(of:["delete-feed","delete-mark"]),
           !client.bindings.contains(where: {
               $0.fieldID != connector.fieldID && $0.text("kind") == "connector" &&
                   $0.strings("resources").contains(source) && $0["slots"]?["reading"]?["dataset"] == dataset["id"]
           }) {
            erase = .object(["dataset":.string(dataset.fieldID),"revision":.number(Double(current)),"confirmed":.bool(true)])
            datasetName = dataset.fieldName
        } else { erase = nil; datasetName = nil }
    }

    @MainActor func commit(_ client: ComponentClient, delete: Bool) async throws {
        guard !client.busy, client.area == area, client.revision == revision,
              let row = client.bindings.first(where: { $0["id"] == fields["binding"] }),
              let latest = Self(client: client, connector: row, datasetRevision: erase?["revision"]?.intValue),
              latest.fields == fields, !delete || latest.erase == erase else {
            throw ServerError.response(status: 409, message: L10n.text("Reload before saving."))
        }
        var payload = fields
        if delete {
            guard let erase else { throw ServerError.invalidResponse }
            payload["erase"] = erase
        }
        try await client.change("removeRSS",payload,at:revision)
    }
}

struct RSSUnsubscribe: View {
    let client: ComponentClient
    let connector: ComponentJSON
    var datasetRevision: Int?
    var retainHistory: Bool?
    @Binding var error: String?
    @ViewState private var choice: RSSRemoval?
    @ViewState private var destructive: RSSRemoval?
    @ViewState private var performing = false

    var body: some View {
        Button(L10n.text("Unsubscribe…")) {
            choice = RSSRemoval(client:client,connector:connector,datasetRevision:datasetRevision)
            if choice == nil { error = L10n.text("Reload before saving.") }
        }.buttonStyle(.desktopFlat)
        .accessibilityIdentifier("rss-unsubscribe")
        .disabled(client.busy || performing)
        .preference(key: SettingsBusyKey.self, value: performing || choice != nil || destructive != nil)
        .onChange(of: client.epoch) { choice = nil; destructive = nil }
        .alert(L10n.text("Unsubscribe from this feed?"),isPresented:presenting($choice),presenting:choice) { request in
            Button(L10n.text("Unsubscribe and keep history")) { perform(request,delete:false) }
            if request.erase != nil {
                Button(L10n.text("Delete history too…"),role:.destructive) { destructive = request }
            }
            Button(L10n.text("Cancel"),role:.cancel) {}.keyboardShortcut(.defaultAction)
        } message: { request in
            Text(verbatim:summary(request))
        }
        .alert(L10n.text("Permanently delete this feed’s history?"),
            isPresented:presenting($destructive),presenting:destructive) { request in
            Button(L10n.text("Unsubscribe and delete history"),role:.destructive) { perform(request,delete:true) }
            Button(L10n.text("Cancel"),role:.cancel) {}.keyboardShortcut(.defaultAction)
        } message: { request in
            Text(verbatim:[request.label,request.source,request.datasetName ?? "",
                L10n.text("This revokes the connector and removes its refresh schedules. Other feeds stay connected."),
                L10n.text("This removes this feed’s group, reading history and favorites from the selected dataset. You cannot undo this.")].joined(separator:"\n"))
        }
    }

    private func summary(_ request: RSSRemoval) -> String {
        var lines = [request.label, request.source, L10n.text("This revokes the connector and removes its refresh schedules. Other feeds stay connected.")]
        if request.erase == nil {
            lines.append(L10n.text("History is retained. Deletion needs an active, unshared feed with both delete permissions and managed writes."))
        } else if let retainHistory {
            lines.append(retainHistory ? L10n.text("You chose to keep this feed’s history.") :
                L10n.text("You chose to remove this feed’s history. Confirm deletion separately to do so."))
        }
        return lines.joined(separator:"\n")
    }

    private func presenting(_ item: Binding<RSSRemoval?>) -> Binding<Bool> {
        Binding(get:{ item.wrappedValue != nil },set:{ if !$0 { item.wrappedValue = nil } })
    }

    private func perform(_ request: RSSRemoval, delete: Bool) {
        guard !performing, !client.busy else { return }
        performing = true
        Task {
            defer { performing = false }
            do { try await request.commit(client,delete:delete) }
            catch { self.error = L10n.error(error.localizedDescription) }
        }
    }
}
