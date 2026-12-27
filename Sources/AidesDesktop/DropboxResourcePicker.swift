import AidesCore
import SwiftUI

struct DropboxFolderList {
    struct Folder: Equatable, Identifiable {
        let id, name: String
    }
    let items: [Folder]
    let partial: Bool

    init(_ result: ComponentJSON) throws {
        guard let rows = result["items"]?.arrayValue, rows.count <= 500,
              let partial = result["partial"]?.boolValue else { throw ServerError.invalidResponse }
        var seen = Set<String>()
        items = try rows.map { row in
            let id = row.fieldID, name = row.text("title")
            guard id.wholeMatch(of:/[a-f0-9]{64}/) != nil, seen.insert(id).inserted,
                  (1...255).contains(name.utf8.count), name == name.trimmed, name != ".", name != "..",
                  name.rangeOfCharacter(from:CharacterSet(charactersIn:"/\\").union(.controlCharacters)) == nil,
                  !name.unicodeScalars.contains(where:{ $0.properties.isBidiControl })
            else { throw ServerError.invalidResponse }
            return Folder(id:id,name:name)
        }
        self.partial = partial
    }

    func selection(_ item: Folder, response: ComponentJSON) throws -> String {
        guard items.contains(item), response["selectedID"] == .string(item.id),
              let resource = response["resource"]?.stringValue,
              ComponentStorageProfile.dropbox.acceptsResources([resource]) else { throw ServerError.invalidResponse }
        return resource
    }
}

struct DropboxResourcePicker: View {
    let client: ComponentClient
    let revision: Int
    let account: ComponentJSON
    @Binding var draft: BindingDraft
    @Binding var files: ComponentFileChoices
    private enum Request: Equatable { case list, select(DropboxFolderList.Folder) }
    @ViewState private var request: Request?
    @ViewState private var folders: DropboxFolderList?
    @ViewState private var candidate: DropboxFolderList.Folder?
    @ViewState private var selectedName: String?
    @ViewState private var failure = false

    private var current: Bool {
        client.revision == revision && client.areaEnabled && client.project == nil &&
        client.area?.uuidString == draft.value.text("area") && account.fieldID == draft.value.text("connection") &&
        account["installation"] == draft.value["installation"] && client.availableAccounts.contains(account) &&
        ComponentStorageProfile.account(account) == .dropbox &&
        ComponentStorageProfile.dropbox.allows(account.strings("scopes")) &&
        account.strings("serviceOperations").contains("browse")
    }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            if !current {
                Text(L10n.text("Check the Dropbox connection and grant permission to browse folders."))
                    .foregroundStyle(DesktopWarning())
            } else {
                Text(L10n.text("Choose a private top-level folder in the space authorized for Aides. Files and shared folders are omitted."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                if let id = draft.value.strings("resources").first?.split(separator:"/").last {
                    if let selectedName {
                        SettingsDetail(L10n.text("Folder"), value: selectedName)
                        DisclosureGroup(L10n.text("Technical details")) {
                            SettingsDetail(ccText("Folder ID", "文件夹编号"), value: String(id))
                        }
                    } else {
                        SettingsDetail(ccText("Folder ID", "文件夹编号"), value: String(id))
                    }
                }
                if request != nil {
                    SettingsActions {
                        ProgressView().controlSize(.small)
                        Button(L10n.text("Cancel")) { request = nil; candidate = nil }
                    }
                } else if let candidate {
                    Text(verbatim:candidate.name).desktopUIFont(.headline)
                    Text(L10n.text("Changing folders clears previous operations and file permissions."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    SettingsActions {
                        Button(L10n.text("Cancel")) { self.candidate = nil }
                        Button(L10n.text("Use this folder")) { request = .select(candidate) }
                            .buttonStyle(.desktopFlatProminent)
                            .accessibilityIdentifier("dropbox-confirm-folder")
                    }
                } else {
                    Button(L10n.text("List Dropbox folders…")) { request = .list }
                        .accessibilityIdentifier("dropbox-list-folders")
                    if let folders {
                        if folders.items.isEmpty && !folders.partial {
                            Text(L10n.text("No private folder found. Create a folder in Dropbox and reload."))
                        } else if !folders.items.isEmpty {
                            DesktopPicker(L10n.text("Choose a Dropbox folder…"), selection: Binding<String?>(
                                get: { candidate?.id },
                                set: { id in
                                    guard current, request == nil,
                                          let item = folders.items.first(where: { $0.id == id }),
                                          self.folders?.items.contains(item) == true else { return }
                                    candidate = item
                                }
                            ), options: folders.items.map {
                                DesktopOption<String?>($0.id, $0.name, systemImage: "folder")
                            }, showsLabel: false)
                        }
                        if folders.partial {
                            Text(L10n.text("Only part of the Dropbox folder list is available."))
                                .foregroundStyle(DesktopWarning())
                        }
                    }
                }
                if failure {
                    Text(L10n.text("Could not verify Dropbox folders. Check access and reload the list."))
                        .foregroundStyle(DesktopWarning())
                }
                Text(L10n.text("New uploads stop on conflict. Replacing a file requires its current version and approval."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                Text(L10n.text("Files can copy between authorized locations. Copies to or from the workspace host require separate output or source access."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
        }
        .buttonStyle(.desktopFlat)
        .privacySensitive()
        .task(id:request) { if let request { await run(request) } }
        .onChange(of:current) { _, live in
            if !live { request = nil; folders = nil; candidate = nil; selectedName = nil }
        }
    }

    private func run(_ task: Request) async {
        guard current, let area = client.area, let workspace = client.catalog?["workspaceID"] else { return }
        let epoch = client.epoch
        failure = false
        defer { if !Task.isCancelled && request == task { request = nil } }
        var input: ComponentClient.Payload = ["workspaceID":workspace,"area":.string(area.uuidString),
            "installation":account["installation"] ?? .null,"connection":.string(account.fieldID),
            "revision":.number(Double(revision)),"hostCapabilities":HostCapability.advertisement]
        if case let .select(item) = task { input["selectedID"] = .string(item.id) }
        do {
            let result = try await client.request("dropboxChoices",input)
            guard current, epoch == client.epoch, !Task.isCancelled, request == task else { return }
            switch task {
            case .list: folders = try DropboxFolderList(result)
            case .select(let item):
                guard let folders, item == candidate else { throw ServerError.invalidResponse }
                let resource = try folders.selection(item,response:result)
                draft.selectStorage(.dropbox,account:account.fieldID,folder:resource,files:&files)
                selectedName = item.name
                self.folders = nil
                candidate = nil
            }
        } catch {
            guard !Task.isCancelled, request == task else { return }
            candidate = nil
            folders = nil
            failure = true
        }
    }
}
