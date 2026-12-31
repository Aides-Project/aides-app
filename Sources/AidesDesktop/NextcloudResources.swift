import AidesCore
import Foundation
import SwiftUI

struct NextcloudChoice: Equatable, Identifiable {
    let id: String
    let name: String
    let writable: Bool

    static func systemBook(_ id: String) -> Bool {
        ["system","system-addressbook","z-server-generated--system"].contains(id.lowercased())
    }

    static func valid(_ id: String, entry: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= 512, id == id.trimmed,
              id.rangeOfCharacter(from: CharacterSet(charactersIn: "\\").union(.controlCharacters)) == nil,
              id.range(of: "%[0-9a-fA-F]{2}", options: .regularExpression) == nil,
              !id.unicodeScalars.contains(where: { $0.properties.isBidiControl }) else { return false }
        if entry == "nextcloud" {
            if id == "/" { return true }
            let segments = id.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            return id.hasPrefix("/") && segments.count <= 64 &&
                segments.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }
        }
        return ["caldav","carddav"].contains(entry) && !id.contains("/") && id != "." && id != ".."
    }

    static func page(_ payload: ComponentJSON, entry: String, parent: String) throws -> [Self] {
        guard let items = payload["items"]?.arrayValue, items.count <= 4096,
              entry != "nextcloud" || valid(parent, entry: entry) else { throw ServerError.invalidResponse }
        var seen = Set<String>()
        return try items.map { item in
            let id = item.fieldID, name = item.fieldName
            guard let writable = item["writable"]?.boolValue, valid(id, entry: entry), seen.insert(id).inserted,
                  !name.isEmpty, name.utf8.count <= 512,
                  name.rangeOfCharacter(from: .controlCharacters) == nil,
                  !name.unicodeScalars.contains(where: { $0.properties.isBidiControl })
            else { throw ServerError.invalidResponse }
            if entry == "nextcloud" {
                let prefix = parent == "/" ? "/" : parent + "/"
                guard id.utf8.starts(with: prefix.utf8), id != "/",
                      !id.dropFirst(prefix.count).contains("/") else { throw ServerError.invalidResponse }
            }
            return Self(id: id, name: name, writable: writable && !(entry == "carddav" && systemBook(id)))
        }
    }

    @MainActor
    static func fetch(client: ComponentClient, revision: Int, service: ServiceResourceSelection,
                      account: ComponentJSON, parent: String) async throws -> [Self] {
        guard let workspace = client.catalog?["workspaceID"], client.revision == revision,
              client.availableAccounts.contains(account), service.accepts(account),
              service.entry == service.profile, ComponentServiceSource.source(service.entry)?.requiresNextcloudLogin == true
        else { throw ServerError.invalidResponse }
        var fields: ComponentClient.Payload = [
            "hostCapabilities": HostCapability.advertisement, "workspaceID": workspace,
            "revision": .number(Double(revision)), "installation": .string(service.installation),
            "entry": .string(service.entry), "connection": .string(account.fieldID)
        ]
        if service.entry == "nextcloud" {
            guard valid(parent, entry: service.entry) else { throw ServerError.invalidResponse }
            fields["parent"] = .string(parent)
        }
        let payload = try await client.request("nextcloudChoices", fields)
        guard client.revision == revision, workspace == client.catalog?["workspaceID"],
              client.availableAccounts.contains(account) else { throw CancellationError() }
        return try page(payload, entry: service.entry, parent: parent)
    }
}

struct NextcloudResourcePicker: View {
    let client: ComponentClient
    let revision: Int
    let service: ServiceResourceSelection
    let account: ComponentJSON
    let selected: String?
    let choose: (NextcloudChoice?) -> Void
    @ViewState private var parent = "/"
    @ViewState private var page: [NextcloudChoice]?
    @ViewState private var failed = false
    @ViewState private var request: UUID?
    @ViewState private var confirmingRoot = false

    private var files: Bool { service.entry == "nextcloud" }
    private var current: Bool { client.revision == revision && client.availableAccounts.contains(account) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            DesktopSectionHeader(NextcloudCopy.title(service.entry))
            if let selected {
                SettingsDetail(L10n.text("Selected"), value: selected)
                Button(L10n.text("Clear selection")) { choose(nil) }
            }
            if files {
                Text(L10n.text("Changing the root clears local file access. To save a copy, choose an output folder and allow file listing, download, save and storage."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                Text(verbatim: parent).desktopUIFont(.body).textSelection(.enabled)
            }
            SettingsActions {
                if files, parent != "/" {
                    Button(L10n.text("Up one folder")) {
                        let parts = parent.split(separator: "/").dropLast()
                        load("/" + parts.joined(separator: "/"))
                    }
                }
                Button(page == nil && !failed ? L10n.text("Browse available resources") : L10n.text("Reload")) {
                    load(parent)
                }.accessibilityIdentifier("nextcloud-discover-" + service.entry)
                if files, page != nil {
                    Button(L10n.text("Choose this folder")) {
                        if parent == "/" { confirmingRoot = true }
                        else { selectFolder() }
                    }
                }
            }
            .disabled(request != nil && page == nil && !failed)
            if request != nil && page == nil && !failed { ProgressView().controlSize(.small) }
            if !current {
                Text(L10n.text("The connection changed. Reopen this setting to verify access.")).foregroundStyle(DesktopWarning())
            } else if failed {
                Text(L10n.text("Could not verify access. Check this connection and its permissions, then reload."))
                    .foregroundStyle(DesktopWarning())
            }
            if let page {
                if page.isEmpty {
                    Text(files ? L10n.text("No subfolders") :
                            L10n.text("No readable collections")).foregroundStyle(DesktopSecondary())
                }
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(page) { choice in
                        Button {
                            if files { load(choice.id) } else { choose(choice) }
                        } label: {
                            let title = files ? (choice.id.split(separator: "/").last.map(String.init) ?? choice.id) : choice.name
                            Label {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: title)
                                    if !files && page.contains(where: { $0.id != choice.id && $0.name == choice.name }) {
                                        Text(verbatim: choice.id).desktopUIFont(.caption)
                                    }
                                    if !files && !choice.writable {
                                        Text(L10n.text("Read only")).desktopUIFont(.caption)
                                    }
                                }.fixedSize(horizontal: false, vertical: true)
                            } icon: {
                                Image(systemName: files ? "folder" : choice.id == selected ? "checkmark.circle.fill" : "circle")
                            }
                        }
                    }
                }
            }
        }
        .buttonStyle(.desktopFlat)
        .disabled(!current || client.busy)
        .onChange(of: current) { _, active in
            if !active { confirmingRoot = false; page = nil; request = nil; failed = true }
        }
        .task(id: request) {
            guard let ticket = request else { return }
            do {
                let values = try await NextcloudChoice.fetch(client: client, revision: revision, service: service,
                                                            account: account, parent: parent)
                guard !Task.isCancelled, request == ticket, current else { return }
                page = values
            } catch { if !Task.isCancelled, request == ticket { failed = true } }
        }
        .alert(L10n.text("Allow the entire files root?"), isPresented: $confirmingRoot) {
            Button(L10n.text("Cancel"), role: .cancel) {}
            Button(L10n.text("Choose entire root")) { selectFolder() }
        } message: {
            let label = client.accountLabel(account)
            Text(L10n.text("This includes every folder in the Nextcloud account \(label)."))
        }
    }

    private func load(_ path: String) {
        parent = path
        page = nil
        failed = false
        request = UUID()
    }

    private func selectFolder() {
        guard current, !client.busy, page != nil else { return }
        choose(NextcloudChoice(id: parent, name: parent, writable: false))
    }
}

enum NextcloudFileAccess {
    static let transfers: Set<String> = ["filelist","digest","save","preview","upload","replace"]

    static func roles(_ account: ComponentJSON?, root: String?) -> Set<String> {
        guard let account, let root, NextcloudChoice.valid(root, entry: "nextcloud"),
              account.text("entry") == "nextcloud" else { return [] }
        let remote = Set(account.strings("serviceOperations"))
        var roles = Set<String>()
        if !remote.isDisjoint(with: ["upload","replace"]) { roles.insert("source") }
        if remote.contains("download") { roles.insert("output") }
        return roles
    }

    static func permitted(_ operations: Set<String>, binding: ComponentJSON, files: ComponentFileChoices,
                          roles: Set<String>) -> Set<String> {
        var available = operations.subtracting(transfers)
        let retained = binding["fileSelections"]?["source"]
        let retainedActions = Set(retained?.strings("actions") ?? [])
        let retainedSource = !files.removed.contains("source") &&
            retained?["resource"] == binding.items("resources").first &&
            (retainedActions == ["list","read"] || retainedActions == ["read"])
        let source = roles.contains("source") && (files.roles.contains("source") ?
            ServiceUploadSelection.chosen(binding, files: files) : retainedSource)
        let output = roles.contains("output") && (files.roles.contains("output") ||
            (!files.removed.contains("output") &&
             binding["fileSelections"]?["output"]?["resource"] == binding.items("resources").first &&
             binding["fileSelections"]?["output"]?.strings("actions") == ["create"]))
        if source { available.formUnion(["filelist","digest","upload","replace"]) }
        if output { available.formUnion(["filelist","preview","save"]) }
        return available.intersection(operations)
    }
}
