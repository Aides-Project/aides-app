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
    @ViewState private var exportedFile: String?
    @ViewState private var draft = AreaCollectionDraft()
    @FocusState private var editingName: Bool
    @ViewState private var owner = WorkspacePresentation()

    private struct DatasetDetail {
        let title: String
        let text: String
        let code: Bool
        let scope: AreaDataScope
    }

    private var scope: AreaDataScope? { AreaDataScope(workspace, client: client, revision: revision) }
    private var areaName: String { workspace.state.areas.first { $0.id == client.area }?.name ?? "" }
    private var canCreate: Bool { client.catalog?["copies"]?.arrayValue != nil }
    private var supportsImport: Bool { workspace.isLocalMode || client.catalog?["copyImportVersion"]?.intValue == 1 }

    var body: some View {
        let rows = AreaCollection.list(client)
        ZStack {
            Form {
                if scope != nil {
                    Section {
                        if draft.isEditing {
                            newCollection
                        } else {
                            collectionActions(empty: rows.isEmpty)
                        }
                        ForEach(rows) { row in
                            collection(row)
                        }
                    }
                }
            }
            .formStyle(.desktopSettings)
            .componentSettingsStyle()
            .disabled(loading || detail != nil || scope == nil)
            .opacity(detail == nil ? 1 : 0)
            .accessibilityHidden(detail != nil)
            .managementFocusRestore(coveredBy: detail != nil)
            if let detail, detail.scope == scope { reader(detail) }
        }
        .background { WorkspaceWindowAnchor(owner: owner) }
        .safeAreaInset(edge: .top) {
            if loading { ProgressView().controlSize(.small).padding(8).accessibilityLabel(L10n.text("Loading")) }
            else if error != nil || scope == nil {
                SettingsPairLayout(stackedSpacing: 8) {
                    Text(verbatim: error ?? L10n.text("Reload before saving."))
                        .foregroundStyle(DesktopWarning()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L10n.text("Reload")) {
                        guard !loading, !client.busy, confirmation == nil else { return }
                        loading = true
                        error = nil
                        Task {
                            defer { loading = false }
                            await client.refresh(force: true)
                        }
                    }
                    .buttonStyle(.desktopFlat)
                    .accessibilityIdentifier("area-data-reload")
                }.padding(12)
            } else if let exportedFile {
                SettingsPairLayout(stackedSpacing: 8) {
                    Text(verbatim: ccText("Saved \(exportedFile) on this Mac.", "已将“\(exportedFile)”保存到这台 Mac。"))
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L10n.text("Close")) { self.exportedFile = nil }
                        .buttonStyle(.desktopFlat)
                }.padding(12)
            }
        }
        .onChange(of: scope) { previous, current in
            detail = nil
            exportedFile = nil
            if previous?.session != current?.session || previous?.workspaceID != current?.workspaceID ||
                previous?.area != current?.area || !canCreate {
                draft.cancel()
            }
        }
        .preference(key: SettingsBusyKey.self, value: loading)
        .preference(key: SettingsDraftKey.self, value: !draft.name.isEmpty)
    }

    private func collectionActions(empty: Bool) -> some View {
        SettingsPairLayout(stackedSpacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                DesktopSectionHeader(ccText("Collections", "集合"))
                if empty {
                    Text(verbatim: ccText("No collections in this Area.", "此领域还没有集合。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
            }
            SettingsActions {
                if canCreate {
                    Button {
                        error = nil
                        exportedFile = nil
                        draft.begin()
                    } label: {
                        Label(ccText("New collection", "新建集合"), systemImage: "plus")
                    }
                    .buttonStyle(.desktopFlatProminent)
                    .accessibilityIdentifier("area-collection-new")
                }
                Button(L10n.text("Restore from JSON…"), action: restore)
                    .buttonStyle(.desktopFlat)
                    .accessibilityIdentifier("area-data-restore")
            }
        }
    }

    private var newCollection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ComponentSettingText(L10n.text("Collection name"))
            if !workspace.isLocalMode {
                SettingsDetail(L10n.text("Workspace host"), value: workspace.deviceLabel(workspace.files.board.host, includeHost: false))
            }
            TextField("", text: $draft.name)
                .accessibilityLabel(L10n.text("Collection name"))
                .labelsHidden()
                .desktopInput(.name)
                .focused($editingName)
                .task {
                    // Let the activating button release focus before asking
                    // AppKit to attach the field editor to the inserted row.
                    await Task.yield()
                    guard !Task.isCancelled, draft.isEditing, !loading, scope != nil else { return }
                    editingName = true
                }
                .onSubmit(create)
                .accessibilityIdentifier("area-collection-name")
            if draft.tooLong {
                Text(verbatim: draft.name.trimmed.count > 120 ? L10n.text("Use up to 120 characters.") :
                    ccText("Shorten this name to fit the server’s size limit.", "名称超过服务器的大小限制，请缩短。"))
                    .foregroundStyle(DesktopWarning())
            }
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Cancel")) {
                    error = nil
                    draft.cancel()
                }
                .buttonStyle(.desktopFlat)
                .accessibilityIdentifier("area-collection-cancel")
                Button(L10n.text("Create"), action: create)
                    .buttonStyle(.desktopFlatProminent)
                    .disabled(draft.title == nil || !canCreate)
                    .accessibilityIdentifier("area-collection-create")
            }
        }
    }

    private func reader(_ page: DatasetDetail) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { detail = nil } label: {
                Label(L10n.text("Area data"), systemImage: "chevron.left")
            }
            .buttonStyle(.desktopFlat)
            .accessibilityIdentifier("area-data-back")
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    DesktopSectionHeader(page.title)
                    if page.text.trimmed.isEmpty {
                        Text(L10n.text("No readable content.")).foregroundStyle(DesktopSecondary())
                    } else if page.code {
                        Text(verbatim: page.text).desktopCodeFont()
                    } else {
                        Text(verbatim: page.text).desktopContentFont()
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .onExitCommand { detail = nil }
        .accessibilityIdentifier("area-data-preview")
    }

    private func collection(_ row: AreaCollection) -> some View {
        let dataset = row.dataset
        return VStack(alignment: .leading, spacing: 8) {
            SettingsPairLayout(stackedSpacing: 8) {
                HStack(spacing: 8) {
                    if let manager = row.manager {
                        InstalledComponentIcon(item: manager, size: 24, kind: "color")
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: row.documents ? "folder" : "tray")
                            .desktopUIFont(.title3).foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        ComponentSettingText(row.title)
                        if row.paused {
                            Text(L10n.text("Copy verification failed. Access is paused until the collection can be verified on restart."))
                                .foregroundStyle(DesktopWarning())
                        } else {
                            collectionStatus(row)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                if row.canOpen {
                    SettingsActions {
                        if row.documents && supportsImport {
                            Button(L10n.text("Import copies…")) {
                                error = nil
                                exportedFile = nil
                                workspace.chooseDocumentCopies(client: client, target: dataset, library: false, revision: revision,
                                    existing: row.copies, confirmation: $confirmation, error: $error, busy: $loading, window: owner.window)
                            }.accessibilityIdentifier("area-data-import-" + row.id)
                        } else if !row.documents {
                            Button(L10n.text("View")) { export(dataset, preview: true) }
                                .accessibilityIdentifier("area-data-open-" + row.id)
                        }
                        if row.documents {
                            Button(L10n.text("Export")) { export(dataset) }
                        } else {
                            DesktopActionMenu(L10n.text("Export")) {
                                Button("JSON") { export(dataset) }
                                Button("CSV") { export(dataset, format: .csv) }
                            }
                        }
                    }
                }
            }
            if !row.copies.isEmpty {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(row.copies, id: \.fieldID) { copy in
                            if copy.fieldID != row.copies.first?.fieldID { ComponentSettingSeparator() }
                            copyRow(copy, dataset: dataset)
                        }
                    }
                } label: {
                    ComponentDisclosureLabel(ccText("View copies", "查看副本"), summary: String(row.copies.count))
                }
                .componentDisclosure(identifier: "area-data-copies-" + row.id)
            }
            collectionDetails(row)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("area-data-collection-" + row.id)
    }

    private func collectionStatus(_ row: AreaCollection) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let notice = row.managerNotice(in: client) { Text(verbatim: notice) }
            if row.sourceBound {
                Text(verbatim: ccText("View this data in its source component. It can’t be exported or transferred.",
                                      "请在来源组件中查看。此集合不能导出或移交。"))
            } else if row.documents {
                if client.catalog?["copies"]?.arrayValue == nil {
                    Text(verbatim: ccText("Update the App Server to list copies.", "请更新 App Server 后查看副本。"))
                } else if !supportsImport {
                    Text(L10n.text("Update the App Server to import copies from this Mac."))
                } else if row.copies.isEmpty {
                    Text(L10n.text("No documents imported."))
                }
            } else if let count = row.dataset["recordCount"]?.intValue, count >= 0 {
                Text(verbatim: ccText(count == 1 ? "1 record" : "\(count) records", "\(count) 条记录"))
                    .monospacedDigit()
            }
        }
        .desktopUIFont(.callout)
        .foregroundStyle(DesktopSecondary())
    }

    private func collectionDetails(_ row: AreaCollection) -> some View {
        let managers = row.managers(in: client.installations)
        return DisclosureGroup(row.paused ? ccText("View details", "查看详情") : ccText("Manage collection", "管理集合")) {
            VStack(alignment: .leading, spacing: 12) {
                if !row.paused {
                    SettingsPairLayout(stackedSpacing: 8) {
                        if !managers.isEmpty {
                            DesktopActionMenu(L10n.text("Change manager")) {
                                ForEach(managers, id: \.fieldID) { item in
                                    let title = AreaCollection.distinct(item.componentName, id: item.fieldID,
                                        matches: managers.filter { $0.componentName == item.componentName })
                                    Button { reviewTransfer(row.dataset, to: item) } label: {
                                        ComponentLabel(item: item, title: title)
                                    }
                                }
                            }
                        } else if !row.sourceBound {
                            Text(verbatim: ccText("No other installed component can manage this collection.",
                                                  "没有其他已安装的组件可接管此集合。"))
                                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        }
                        Button(ccText("Delete collection…", "删除集合…"), role: .destructive) { delete(row.dataset) }
                            .buttonStyle(.desktopFlat)
                            .accessibilityIdentifier("area-data-delete-" + row.id)
                    }
                }
                identifier(ccText("Dataset ID", "数据集 ID"), row.id)
                if let revision = row.dataset["revision"]?.intValue {
                    SettingsDetail(ccText("Revision", "修订号"), value: String(revision)).monospacedDigit()
                }
                if let manager = row.manager {
                    if manager.componentName != row.dataset.fieldName {
                        SettingsDetail(ccText("Managing component", "管理组件"), value: manager.componentName)
                    }
                    if let version = manager["manifest"]?["version"]?.stringValue {
                        SettingsDetail(L10n.text("Version"), value: version).monospacedDigit()
                    }
                    let source = manager.isOfficial ? L10n.text("Official") :
                        (manager.text("source") == "local" ? L10n.text("Local") : L10n.text("Community"))
                    SettingsDetail(L10n.text("Source"), value: source)
                    if !manager.text("repository").isEmpty {
                        SettingsDetail(L10n.text("Repository"), value: manager.text("repository"))
                    }
                    identifier(L10n.text("Installation"), manager.fieldID)
                }
            }
        }
        .componentDisclosure(identifier: "area-data-manage-" + row.id)
    }

    private func identifier(_ label: String, _ value: String) -> some View {
        ComponentSettingRow(label) {
            Text(verbatim: value).desktopCodeFont().textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }

    private func copyRow(_ row: ComponentJSON, dataset: ComponentJSON) -> some View {
        ComponentSettingRow {
            ComponentSettingText(row.fieldName)
            if let version = row["version"]?.intValue {
                ComponentSettingText(AreaDataReview.field(L10n.text("Version"), String(version)), .detail)
                    .monospacedDigit()
            }
        } control: {
            SettingsActions {
                Button(L10n.text("View")) { read(row, set: dataset, save: false) }
                Button(L10n.text("Export")) { read(row, set: dataset, save: true) }
                Button(L10n.text("Remove copy"), role: .destructive) { remove(row, set: dataset) }
                    .buttonStyle(.desktopFlat)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("area-data-copy-" + row.fieldID)
    }

    private func perform(_ action: @escaping @MainActor (AreaDataScope) async throws -> Void) {
        guard !loading, !client.busy, confirmation == nil, let scope else { return }
        loading = true
        error = nil
        exportedFile = nil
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
        guard canCreate, let title = draft.title else { return }
        perform { pin in
            try await client.changeData("createCollection", ["area": .string(pin.area.uuidString), "name": .string(title)], at: revision)
            if pin.session == ChatSession(workspace) { draft.created(title) }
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
            if client.supportsMembership && !client.isMember(item) {
                lines.append(ccText("The new manager still needs to be added to this Area.",
                                    "移交后仍需将新管理组件加入此领域。"))
            }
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
            let result: ComponentJSON
            do {
                result = try await client.requestData("export", ["dataset": .string(dataset.fieldID), "format": .string(format.rawValue)])
            } catch ServerError.response(403, let reason) {
                let next = ccText("Access to \(dataset.fieldName) was denied. Check access in the source component.",
                                  "无权访问“\(dataset.fieldName)”，请检查来源组件中的访问权限。")
                throw StorageError(next + "\n" + L10n.error(reason))
            }
            guard let value = result["data"] else { throw ServerError.invalidResponse }
            try scope.check(workspace, client: client)
            if preview {
                let text = await Task.detached {
                    if let records = value["records"]?.objectValue,
                       records.values.allSatisfy({ $0.arrayValue?.isEmpty == true }) { return "" }
                    return (value["records"] ?? value.updating("attachments", nil).updating("files", nil)).prettyJSON
                }.value
                try scope.check(workspace, client: client)
                let limit = 200_000
                let hint = text.count > limit ? "\n\n" + L10n.text("Preview shortened. Export to see all records.") : ""
                detail = DatasetDetail(title: dataset.fieldName, text: String(text.prefix(limit)) + hint, code: true, scope: scope)
                return
            }
            let panel = format.exportPanel(dataset: dataset)
            panel.message = ccText("Save on this Mac. Replacing a file overwrites its contents.",
                                   "保存到这台 Mac。替换已有文件会覆盖其内容。")
            guard let url = try await choose(panel, scope) else { return }
            let data = try await Task.detached { try format.encode(value) }.value
            try scope.check(workspace, client: client)
            try data.write(to: url, options: .atomic)
            exportedFile = url.lastPathComponent
        }
    }

    private func read(_ row: ComponentJSON, set: ComponentJSON, save: Bool) {
        perform { scope in
            guard let version = row["version"], version.intValue != nil else { throw ServerError.invalidResponse }
            let result = try await client.requestData("copyDetail", ["dataset": .string(set.fieldID),
                "document": .string(row.fieldID), "version": version, "export": .bool(save)])
            try scope.check(workspace, client: client)
            if !save {
                guard let text = result["text"]?.stringValue else { throw ServerError.invalidResponse }
                detail = DatasetDetail(title: row.fieldName, text: text, code: false, scope: scope)
                return
            }
            let bytes = try AreaCopyExport.verifiedBytes(result, for: row)
            let panel = NSSavePanel()
            panel.nameFieldStringValue = row.fieldName
            panel.message = ccText("Save on this Mac.", "保存到这台 Mac。") + "\n" +
                L10n.text("Choose a new file name. Existing files cannot be replaced.")
            if let type = UTType(filenameExtension: (row.fieldName as NSString).pathExtension) {
                panel.allowedContentTypes = [type]
            }
            guard let url = try await choose(panel, scope) else { return }
            try AreaCopyExport.write(bytes, to: url)
            exportedFile = url.lastPathComponent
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
        let payload = try scopedData(fields)
        do {
            try await change(action, payload, at: expected)
        } catch {
            // A lost reply can follow a committed change. change() reconciles
            // the catalog once. Never replay a create, restore or transfer.
            if case ServerError.response(let status, _) = error, (400..<500).contains(status) { throw error }
            let next = ccText("The change wasn’t confirmed. Check the collection list before trying again.",
                              "尚未确认更改结果。请先核对集合列表，再决定是否重试。")
            throw StorageError(next + "\n" + L10n.error(error.localizedDescription))
        }
    }
}
