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
    @ViewState private var owner = WorkspacePresentation()

    private struct DatasetDetail {
        let title: String
        let text: String
        let code: Bool
        let scope: AreaDataScope
    }

    private var scope: AreaDataScope? { AreaDataScope(workspace, client: client, revision: revision) }
    private var areaName: String { workspace.state.areas.first { $0.id == client.area }?.name ?? "" }
    private var datasets: [ComponentJSON] {
        client.datasets.sorted { $0.fieldName == $1.fieldName ? $0.fieldID < $1.fieldID :
            $0.fieldName.localizedStandardCompare($1.fieldName) == .orderedAscending }
    }

    var body: some View {
        ZStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        if client.datasets.isEmpty {
                            Text(L10n.text("Create a document collection or restore a dataset from a JSON backup."))
                                .foregroundStyle(DesktopSecondary())
                        }
                        if client.catalog?["copies"] != nil {
                            DesktopEditableField(L10n.text("Collection name"), text: $name, kind: .name)
                                .accessibilityIdentifier("area-collection-name")
                            if name.trimmed.count > 120 {
                                Text(L10n.text("Use up to 120 characters.")).foregroundStyle(DesktopWarning())
                            }
                        }
                        SettingsActions {
                            if client.catalog?["copies"] != nil {
                                Button(L10n.text("New collection"), action: create)
                                    .disabled(!(1...120).contains(name.trimmed.count))
                                    .accessibilityIdentifier("area-collection-create")
                            }
                            Button(L10n.text("Restore from JSON…"), action: restore)
                                .accessibilityIdentifier("area-data-restore")
                        }
                    }
                } header: { DesktopSectionHeader(areaName.isEmpty ? L10n.text("Area data") : areaName) }
                ForEach(datasets, id: \.fieldID) { dataset in
                    collection(dataset)
                }
            }
            .formStyle(.desktopSettings)
            .disabled(loading || detail != nil)
            .opacity(detail == nil ? 1 : 0)
            .accessibilityHidden(detail != nil)
            .managementFocusRestore(coveredBy: detail != nil)
            if let detail, detail.scope == scope { reader(detail) }
        }
        .background { WorkspaceWindowAnchor(owner: owner) }
        .safeAreaInset(edge: .top) {
            if loading { ProgressView().controlSize(.small).padding(8).accessibilityLabel(L10n.text("Loading")) }
            else if let error {
                Text(verbatim: error).foregroundStyle(DesktopWarning()).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true).padding(12)
            }
        }
        .onChange(of: scope) { detail = nil }
        .preference(key: SettingsBusyKey.self, value: loading)
        .preference(key: SettingsDraftKey.self, value: !name.isEmpty)
    }

    private func reader(_ page: DatasetDetail) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { detail = nil } label: {
                Label(L10n.text("Area data"), systemImage: "chevron.left")
            }
            .accessibilityIdentifier("area-data-back")
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    DesktopSectionHeader(page.title)
                    if page.code {
                        Text(verbatim: page.text).desktopCodeFont()
                    } else {
                        Text(verbatim: page.text).desktopContentFont()
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Done")) { detail = nil }
            }
        }
        .padding(16)
        .onExitCommand { detail = nil }
        .accessibilityIdentifier("area-data-preview")
    }

    private func collection(_ dataset: ComponentJSON) -> some View {
        let documents = dataset.flag("documents")
        let rows = client.catalog?.items("copies").filter { $0.text("binding") == dataset.fieldID } ?? []
        let managers = client.installations.filter { !$0.flag("invalid") && $0.fieldID != dataset.text("manager") }
        return Section {
            VStack(alignment: .leading, spacing: 8) {
                if let manager = client.installations.first(where: { $0.fieldID == dataset.text("manager") }) {
                    ComponentLabel(item: manager)
                } else {
                    Text(L10n.text("No managing component")).foregroundStyle(DesktopSecondary())
                }
                if dataset.flag("quarantined") {
                    Text(L10n.text("Copy verification failed. Access is paused until the collection can be verified on restart."))
                        .foregroundStyle(DesktopWarning())
                } else {
                    SettingsActions {
                        if documents {
                            Button(L10n.text("Import copies…")) {
                                error = nil
                                workspace.chooseDocumentCopies(client: client, target: dataset, library: false, revision: revision,
                                    existing: rows, confirmation: $confirmation, error: $error, busy: $loading, window: owner.window)
                            }.accessibilityIdentifier("area-data-import-" + dataset.fieldID)
                        } else {
                            Button(L10n.text("View")) { export(dataset, preview: true) }
                                .accessibilityIdentifier("area-data-open-" + dataset.fieldID)
                        }
                        Menu(L10n.text("Export")) {
                            Button("JSON") { export(dataset) }
                            if !documents { Button("CSV") { export(dataset, format: .csv) } }
                        }.desktopSelectionControl()
                        if !managers.isEmpty {
                            Menu(L10n.text("Change manager")) {
                                ForEach(managers, id: \.fieldID) { item in
                                    Button { reviewTransfer(dataset, to: item) } label: { ComponentLabel(item: item) }
                                }
                            }.desktopSelectionControl()
                        }
                        Button(L10n.text("Delete…"), role: .destructive) { delete(dataset) }
                            .accessibilityIdentifier("area-data-delete-" + dataset.fieldID)
                    }
                }
                DisclosureGroup(L10n.text("Details")) {
                    Text(verbatim: dataset.fieldID + " · v" + (dataset["revision"]?.printable ?? "–"))
                        .desktopUIFont(.caption).textSelection(.enabled)
                }
            }
            if documents && !dataset.flag("quarantined") {
                if rows.isEmpty {
                    Text(L10n.text("No documents imported.")).foregroundStyle(DesktopSecondary())
                }
                ForEach(rows, id: \.fieldID) { row in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: row.fieldName + " · v" + (row["version"]?.printable ?? "–"))
                            .fixedSize(horizontal: false, vertical: true)
                        SettingsActions {
                            Button(L10n.text("View")) { read(row, set: dataset, save: false) }
                            Button(L10n.text("Export")) { read(row, set: dataset, save: true) }
                            Button(L10n.text("Remove copy"), role: .destructive) { remove(row, set: dataset) }
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("area-data-copy-" + row.fieldID)
                }
            }
        } header: {
            DesktopSectionHeader(ComponentConfiguration.choiceLabel(dataset, in: client.datasets))
        }
    }

    private func perform(_ action: @escaping @MainActor (AreaDataScope) async throws -> Void) {
        guard !loading, !client.busy, confirmation == nil, let scope else { return }
        loading = true
        error = nil
        Task {
            defer { loading = false }
            do {
                try scope.check(workspace, client: client)
                try await action(scope)
            } catch {
                if scope.session == ChatSession(workspace) {
                    self.error = L10n.error(error.localizedDescription)
                }
            }
        }
    }

    private func choose(_ panel: NSSavePanel, _ scope: AreaDataScope) async throws -> URL? {
        guard let window = owner.window, window.attachedSheet == nil else { return nil }
        guard await panel.beginSheetModal(for: window) == .OK, owner.window === window else { return nil }
        try scope.check(workspace, client: client)
        return panel.url
    }

    private func create() {
        let title = name.trimmed
        guard (1...120).contains(title.count) else { return }
        perform { pin in
            try await client.changeData("createCollection", ["area": .string(pin.area.uuidString), "name": .string(title)], at: revision)
            if pin.session == ChatSession(workspace), name.trimmed == title { name = "" }
        }
    }

    private func reviewTarget(_ dataset: ComponentJSON) -> [String] {
        AreaDataReview.target(area: areaName, dataset: dataset,
                              host: workspace.deviceLabel(workspace.files.board.host, includeHost: false))
    }

    private func delete(_ dataset: ComponentJSON) {
        guard let scope else { return }
        confirmation = ComponentConfirmation(title: L10n.text("Permanently delete this dataset?"),
            summary: (reviewTarget(dataset) + [
                L10n.text("All records and imported copies will be lost.")
            ]).joined(separator: "\n"),
            button: L10n.text("Delete"), destructive: true) {
            try scope.check(workspace, client: client)
            try await client.changeData("deleteDataset", ["dataset": .string(dataset.fieldID)], at: revision)
        }
    }

    private func remove(_ row: ComponentJSON, set: ComponentJSON) {
        guard let id = UUID(uuidString: row.fieldID), let collection = UUID(uuidString: set.fieldID),
              let version = row["version"]?.intValue, let scope else { return }
        confirmation = ComponentConfirmation(title: L10n.text("Remove copy?"),
            summary: (reviewTarget(set) + [
                AreaDataReview.field(L10n.text("File"), row.fieldName),
                AreaDataReview.field(L10n.text("Version"), String(version)),
                L10n.text("The workspace copy and its references will be removed. The original file is unchanged.")
            ]).joined(separator: "\n"),
            button: L10n.text("Remove"), destructive: true) {
            try scope.check(workspace, client: client)
            try await workspace.editDocuments(.deleteCopy(collection, id, version), client: client, revision: revision)
        }
    }

    private func reviewTransfer(_ dataset: ComponentJSON, to item: ComponentJSON) {
        perform { scope in
            let request: ComponentClient.Payload = ["dataset": .string(dataset.fieldID),
                "installation": .string(item.fieldID), "area": .string(scope.area.uuidString)]
            let preview = try await client.requestData("migrationPreview", request)
            try scope.check(workspace, client: client)
            let migration = preview["migration"]
            var lines = reviewTarget(dataset)
            if let previous = client.installations.first(where: { $0.fieldID == dataset.text("manager") }) {
                lines.append(AreaDataReview.field(ccText("Current manager", "当前管理组件"), previous.componentName))
            }
            lines += AreaDataReview.manager(item)
            if let migration {
                guard let from = migration["from"]?.intValue, let to = migration["to"]?.intValue,
                      !migration.strings("changes").isEmpty else { throw ServerError.invalidResponse }
                lines.append(L10n.text("Dataset version") + " \(from) → \(to)")
                lines.append(contentsOf: migration.strings("changes"))
                lines.append(L10n.text("The changes apply to a verified copy. Reconnect bindings after the upgrade."))
            } else if !preview.flag("compatible") { throw ServerError.invalidResponse }
            if !dataset.text("manager").isEmpty {
                lines.append(L10n.text("The previous manager will lose write access."))
            }
            confirmation = ComponentConfirmation(
                title: migration == nil ? L10n.text("Change manager?") : L10n.text("Upgrade this dataset?"),
                summary: lines.joined(separator: "\n"),
                button: migration == nil ? L10n.text("Change manager") : L10n.text("Upgrade dataset")) {
                    try scope.check(workspace, client: client)
                    var payload = request
                    payload["migration"] = migration
                    try await client.changeData("transfer", payload, at: revision)
                }
        }
    }

    private func restore() {
        perform { scope in
            guard let url = try await choose(AreaDatasetFormat.restorePanel(), scope) else { return }
            let protected = workspace.files.protected
            let snapshot = try await Task.detached { try AreaRestoreSnapshot.read(url, protected: protected) }.value
            try scope.check(workspace, client: client)
            let lines = [workspace.importDeviceSummary,
                         AreaDataReview.field(L10n.text("Area"), areaName),
                         AreaDataReview.field(L10n.text("File"), url.lastPathComponent),
                         AreaDataReview.field(L10n.text("Dataset"), snapshot.data.fieldName),
                         AreaDataReview.field(L10n.text("Records"), String(snapshot.records)),
                         AreaDataReview.field(L10n.text("Imported copies"), String(snapshot.copies)),
                         L10n.text("Restoring creates a separate dataset. Existing data stays unchanged.")]
            confirmation = ComponentConfirmation(title: L10n.text("Restore this dataset?"),
                summary: lines.joined(separator: "\n"), button: L10n.text("Restore")) {
                try scope.check(workspace, client: client)
                try await client.changeData("restore", ["area": .string(scope.area.uuidString), "data": snapshot.data], at: revision)
            }
        }
    }

    private func export(_ dataset: ComponentJSON, format: AreaDatasetFormat = .json, preview: Bool = false) {
        perform { scope in
            let result = try await client.requestData("export", ["dataset": .string(dataset.fieldID), "format": .string(format.rawValue)])
            guard let value = result["data"] else { throw ServerError.invalidResponse }
            try scope.check(workspace, client: client)
            if preview {
                let text = await Task.detached { value.updating("attachments", nil).updating("files", nil).prettyJSON }.value
                try scope.check(workspace, client: client)
                let limit = 200_000
                let hint = text.count > limit ? "\n\n" + L10n.text("Preview shortened. Export to see all records.") : ""
                detail = DatasetDetail(title: dataset.fieldName, text: String(text.prefix(limit)) + hint, code: true, scope: scope)
                return
            }
            guard let url = try await choose(format.exportPanel(dataset: dataset), scope) else { return }
            let data = try await Task.detached { try format.encode(value) }.value
            try scope.check(workspace, client: client)
            try data.write(to: url, options: .atomic)
        }
    }

    private func read(_ row: ComponentJSON, set: ComponentJSON, save: Bool) {
        perform { scope in
            guard let version = row["version"], version.intValue != nil else { throw ServerError.invalidResponse }
            let result = try await client.requestData("copyDetail", ["dataset": .string(set.fieldID),
                "document": .string(row.fieldID), "version": version, "export": .bool(save)])
            try scope.check(workspace, client: client)
            if !save {
                detail = DatasetDetail(title: row.fieldName, text: result.text("text"), code: false, scope: scope)
                return
            }
            let bytes = try AreaCopyExport.verifiedBytes(result, for: row)
            let panel = NSSavePanel()
            panel.nameFieldStringValue = row.fieldName
            panel.message = L10n.text("Choose a new file name. Existing files cannot be replaced.")
            if let type = UTType(filenameExtension: (row.fieldName as NSString).pathExtension) {
                panel.allowedContentTypes = [type]
            }
            guard let url = try await choose(panel, scope) else { return }
            try AreaCopyExport.write(bytes, to: url)
        }
    }
}

extension LocalImport {
    func copyImpact(existing: [ComponentJSON]) -> String {
        let names = Set(existing.map(\.fieldName))
        return files.keys.sorted().map { name in
            names.contains(name)
                ? AreaDataReview.field(L10n.text("Replaces previous copy and invalidates old references"), name)
                : AreaDataReview.field(L10n.text("File"), name)
        }.joined(separator: "\n")
    }
}

extension ComponentClient {
    /// Older servers reject additional fields in the sharing protocol.
    private func scopedData(_ fields: Payload) throws -> Payload {
        guard let area, project == nil else { throw ServerError.invalidResponse }
        var scoped = fields
        if catalog?["copyImportVersion"]?.intValue == 1 {
            guard let id = catalog?["workspaceID"], UUID(uuidString: id.stringValue ?? "") != nil else {
                throw ServerError.invalidResponse
            }
            scoped["workspaceID"] = id
            scoped["area"] = .string(area.uuidString)
        }
        return scoped
    }

    func requestData(_ action: String, _ fields: Payload) async throws -> ComponentJSON {
        try await request(action, scopedData(fields))
    }

    func changeData(_ action: String, _ fields: Payload, at expected: Int) async throws {
        try await change(action, scopedData(fields), at: expected)
    }
}
