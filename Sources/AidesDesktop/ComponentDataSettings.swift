import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ComponentDataSettings: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    @Binding var confirmation: ComponentConfirmation?
    @Binding var error: String?
    @ViewState private var detail: DatasetDetail?
    @ViewState private var loading = false
    @ViewState private var name = ""

    private struct DatasetDetail: Identifiable {
        var id: String
        var title: String
        var text: String
    }

    var body: some View {
        Section {
            if client.catalog?["copies"] != nil {
                HStack(alignment:.bottom) {
                    TextField("",text:$name).desktopInput(label:L10n.text("Collection name"))
                    Button(L10n.text("New collection")) { create() }.disabled(name.trimmed.isEmpty)
                }
            }
            ForEach(client.datasets, id: \.fieldID) { dataset in
                VStack(alignment: .leading, spacing: 8) {
                    Text(dataset.fieldName + " · " + String(dataset.fieldID.prefix(8))).desktopUIFont(.headline)
                    if let manager = client.installations.first(where: { $0.fieldID == dataset.text("manager") }) {
                        Label(manager.packageLabel, systemImage: manager.componentSymbol).desktopUIFont(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(L10n.text("No managing component")).desktopUIFont(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        if !dataset.flag("documents") { Button(L10n.text("View")) { export(dataset, preview: true) } }
                        Menu(L10n.text("Export")) {
                            Button("JSON") { export(dataset) }
                            if !dataset.flag("documents") { Button("CSV") { export(dataset, format: "csv") } }
                        }.desktopSelectionControl()
                        Menu(L10n.text("Change manager")) {
                            ForEach(client.installations.filter { !$0.flag("invalid") }, id: \.fieldID) { item in
                                Button(item.packageLabel, systemImage: item.componentSymbol) { reviewTransfer(dataset, to:item) }
                            }
                        }.desktopSelectionControl()
                        Spacer()
                        Button(L10n.text("Delete…"), role: .destructive) {
                            confirmation = ComponentConfirmation(title: L10n.text("Permanently delete this dataset?"),
                                summary: dataset.fieldName + " · " + dataset.fieldID + "\n" +
                                    L10n.text("All records and imported copies will be lost."),
                                button: L10n.text("Delete"), destructive: true) {
                                try await client.change("deleteDataset", ["dataset": .string(dataset.fieldID)], at: revision)
                            }
                        }
                    }
                    .disabled(dataset.flag("quarantined"))
                    if dataset.flag("quarantined") {
                        Text(L10n.text("Copy verification failed. Access is paused until the collection can be verified on restart."))
                            .desktopUIFont(.callout).foregroundStyle(.secondary)
                    } else if dataset.flag("documents") { copies(dataset) }
                }
            }
            Button(L10n.text("Restore from JSON…")) { restore() }
        } header: {
            DesktopSectionHeader(L10n.text("Workspace data"))
        }
        .disabled(loading)
        .sheet(item: $detail) { dataset in
            VStack(alignment: .leading) {
                Text(dataset.title).desktopUIFont(.title2)
                ScrollView { Text(dataset.text).textSelection(.enabled).desktopCodeFont() }
                Button(L10n.text("Done")) { detail = nil }.keyboardShortcut(.cancelAction)
            }.padding().frame(width: 480, height: 470)
        }
        .onChange(of: client.epoch) { detail = nil }
    }

    private func reviewTransfer(_ dataset:ComponentJSON, to item:ComponentJSON) {
        guard let area = client.area else { return }
        let epoch = client.epoch
        let expected = revision
        let request:ComponentClient.Payload = ["dataset":.string(dataset.fieldID),
            "installation":.string(item.fieldID),"area":.string(area.uuidString)]
        loading = true
        Task {
            defer { loading = false }
            do {
                let preview = try await client.request("migrationPreview", request)
                guard epoch == client.epoch else { return }
                let migration = preview["migration"]
                var lines = [dataset.fieldName,item.trustedPackageLabel]
                if let migration {
                    guard let from = migration["from"]?.intValue, let to = migration["to"]?.intValue,
                          !migration.strings("changes").isEmpty else { throw ServerError.invalidResponse }
                    lines.append(L10n.text("Dataset version") + " \(from) → \(to)")
                    lines.append(contentsOf:migration.strings("changes"))
                    lines.append(L10n.text("The changes apply to a verified copy. Reconnect bindings after the upgrade."))
                } else if !preview.flag("compatible") { throw ServerError.invalidResponse }
                lines.append(L10n.text("The previous manager will lose write access."))
                confirmation = ComponentConfirmation(
                    title:migration == nil ? L10n.text("Change manager?") : L10n.text("Upgrade this dataset?"),
                    summary:lines.joined(separator:"\n"),
                    button:migration == nil ? L10n.text("Change manager") : L10n.text("Upgrade dataset")) {
                        var payload = request
                        payload["migration"] = migration
                        try await client.change("transfer",payload,at:expected)
                    }
            } catch {
                if epoch == client.epoch { self.error = L10n.error(error.localizedDescription) }
            }
        }
    }

    private func restore() {
        guard let area = client.area else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.resolvesAliases = false
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            confirmation = ComponentConfirmation(title: L10n.text("Restore this dataset?"),
                summary: url.lastPathComponent, button: L10n.text("Restore")) {
                let value = try await Task.detached {
                    try JSONDecoder().decode(ComponentJSON.self, from: LocalImport.read(url, limit: 24_000_000))
                }.value
                try await client.change("restore", ["area": .string(area.uuidString), "data": value], at: revision)
            }
        }
    }

    private func export(_ dataset: ComponentJSON, format: String = "json", preview: Bool = false) {
        loading = true
        Task {
            defer { loading = false }
            do {
                let result = try await client.request("export", ["dataset": .string(dataset.fieldID), "format": .string(format)])
                guard let value = result["data"] else { throw ServerError.invalidResponse }
                if preview {
                    let visible = value.updating("attachments", nil).updating("files", nil)
                    detail = DatasetDetail(id: dataset.fieldID, title: dataset.fieldName, text: String(visible.prettyJSON.prefix(200_000)))
                    return
                }
                let data = format == "csv" ? Data(value.printable.utf8) : try JSONEncoder().encode(value)
                let panel = NSSavePanel()
                panel.allowedContentTypes = format == "csv" ? [.commaSeparatedText] : [.json]
                panel.nameFieldStringValue = "Dataset-" + String(dataset.fieldID.prefix(8)) + "." + format
                let epoch = client.epoch
                panel.begin { response in
                    guard response == .OK, let url = panel.url, epoch == client.epoch else { return }
                    do { try data.write(to: url, options: .atomic) }
                    catch { self.error = L10n.error(error.localizedDescription) }
                }
            } catch { self.error = L10n.error(error.localizedDescription) }
        }
    }
}

extension LocalImport {
    func copyImpact(existing:[ComponentJSON]) -> String {
        let names = Set(existing.map(\.fieldName))
        return files.keys.sorted().map { name in
            name + (names.contains(name) ? " · " + L10n.text("Replaces previous copy and invalidates old references") : "")
        }.joined(separator:"\n")
    }
}

private extension ComponentDataSettings {
    func create() {
        guard let area = client.area else { return }
        Task {
            do {
                try await client.change("createCollection",["area":.string(area.uuidString),"name":.string(name.trimmed)],at:revision)
                name = ""
            } catch { self.error = L10n.error(error.localizedDescription) }
        }
    }

    @ViewBuilder func copies(_ set:ComponentJSON) -> some View {
        let rows = client.catalog?.items("copies").filter { $0.text("binding") == set.fieldID } ?? []
        Button(L10n.text("Import copies…")) { selectCopies(set,existing:rows) }.disabled(!workspace.isLocalMode)
        ForEach(rows,id:\.fieldID) { row in
            HStack {
                Text(verbatim:row.fieldName + " · v" + (row["version"]?.printable ?? "")).lineLimit(2)
                Spacer()
                Button(L10n.text("View")) { read(row,set:set,save:false) }
                Button(L10n.text("Export")) { read(row,set:set,save:true) }
                Button(L10n.text("Remove copy"),role:.destructive) {
                    guard let id = UUID(uuidString:row.fieldID), let collection = UUID(uuidString:set.fieldID), let version = row["version"]?.intValue else { return }
                    confirmation = ComponentConfirmation(title:L10n.text("Remove copy?"),
                        summary:set.fieldName + " · " + row.fieldName,button:L10n.text("Remove"),destructive:true) {
                            try await edit(.deleteCopy(collection,id,version))
                        }
                }
            }
        }
    }

    func read(_ row:ComponentJSON,set:ComponentJSON,save:Bool) {
        let epoch = client.epoch
        Task {
            do {
                guard let version = row["version"] else { throw ServerError.invalidResponse }
                let result = try await client.request("copyDetail",["dataset":.string(set.fieldID),"document":.string(row.fieldID),
                    "version":version,"export":.bool(save)])
                guard epoch == client.epoch else { return }
                if !save {
                    detail = DatasetDetail(id:row.fieldID,title:row.fieldName,text:result.text("text"))
                    return
                }
                guard let bytes = Data(base64Encoded:result.text("content")), LocalImport.digest(bytes) == row.text("digest") else {
                    throw ServerError.invalidResponse
                }
                let panel = NSSavePanel()
                panel.nameFieldStringValue = row.fieldName
                panel.begin { result in
                    guard result == .OK, let url = panel.url, client.epoch == epoch else { return }
                    do { try bytes.write(to:url,options:.withoutOverwriting) }
                    catch { self.error = L10n.error(error.localizedDescription) }
                }
            } catch { self.error = L10n.error(error.localizedDescription) }
        }
    }

    func edit(_ action:ComponentChange) async throws {
        guard revision == client.revision else { throw ServerError.invalidResponse }
        let _: ComponentCatalog = try await workspace.authenticated().post(["context","components"],body:ComponentEdit(revision,action))
        await client.refresh(force:true)
    }

    func selectCopies(_ set:ComponentJSON,existing:[ComponentJSON]) {
        guard let id = UUID(uuidString:set.fieldID) else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.resolvesAliases = false
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            Task {
                do {
                    let batch = try await Task.detached {
                        if url.hasDirectoryPath { return try LocalImport(at:url,documents:true) }
                        guard LocalImport.formats.contains(url.pathExtension.lowercased()) else { throw StorageError("Unsupported file.") }
                        let bytes = try LocalImport.read(url,limit:2097152)
                        return LocalImport(source:LocalImport.digest(bytes),files:[url.lastPathComponent:bytes])
                    }.value
                    confirmation = ComponentConfirmation(title:L10n.text("Import copies?"),
                        summary:[set.fieldName,batch.summary,batch.copyImpact(existing:existing)].joined(separator:"\n"),button:L10n.text("Import")) {
                        guard client.revision == revision else { throw ServerError.invalidResponse }
                        let token = UUID(), directory = try await workspace.componentHandoff()
                        try await Task.detached { try batch.stage(in:directory,id:token) }.value
                        try await edit(.importCopies(id,token))
                    }
                } catch { self.error = L10n.error(error.localizedDescription) }
            }
        }
    }
}
