import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ComponentFileChoices {
    var pins: [String:ComponentFilePin] = [:]
    var remote = [String:ReadyResource]()
    var roles: Set<String> { Set(pins.keys).union(remote.keys) }
    var actions: Set<String> = ["list"]
    var removed = Set<String>()
    var metricSheet = ""
    var metricCell = ""
    var metric: ComponentCellMetric? {
        guard actions == ["metric"], roles.contains("source") else { return nil }
        return ComponentCellMetric(sheet:metricSheet, cell:metricCell)
    }
    var changed: Bool { !roles.isEmpty || !removed.isEmpty }

    mutating func accept(_ selection: ReadyResource) {
        let role = selection.scope.purpose
        remote[role] = selection
        removed.remove(role)
        if role == "source" { actions = Set(selection.scope.fields.strings("actions")) }
    }

    func applyRemote(to value: ComponentJSON, host: UUID?, device: UUID?) throws -> ComponentJSON {
        guard pins.isEmpty else { throw ServerError.invalidResponse }
        var tokens = [String:ComponentJSON]()
        for (role,selection) in remote {
            let expected = ResourceScope(target: selection.scope.target, binding: value, purpose:role,
                folder:selection.scope.folder, actions:role == "output" ? ["create"] : actions,
                metric:role == "source" ? metric : nil)
            guard ["source","output"].contains(role), selection.scope == expected, host == expected.target,
                  device == selection.requester, !removed.contains(role) else { throw ServerError.invalidResponse }
            tokens[role] = .string(selection.id.uuidString)
        }
        return value.updating("fileTokens", .object(tokens))
    }

    func stage(_ value: ComponentJSON, in root: URL) throws -> (ComponentJSON, [URL]) {
        guard remote.isEmpty, let area = UUID(uuidString: value.text("area")), let resource = value.strings("resources").first,
              pins["source"] == nil || !actions.isEmpty, metric?.isValid != false else { throw ServerError.invalidResponse }
        var files = [URL](), tokens = [String:ComponentJSON]()
        do {
            try LocalImport.makeDirectory(root)
            for (role,pin) in pins {
                let grant = ComponentFileGrant(pin: pin, actions: role == "output" ? ["create"] : actions,
                    resource: resource, installation: value.text("installation"), area: area,
                    entry: value.text("entry"), binding: UUID(uuidString: value.text("id")),
                    metric: role == "source" ? metric : nil)
                let token = UUID().uuidString
                let file = root.appending(path: token + ".file-grant")
                try JSONEncoder().encode(grant).write(to: file, options: .withoutOverwriting)
                files.append(file)
                tokens[role] = .string(token)
            }
            return (value.updating("fileTokens", .object(tokens)), files)
        } catch {
            for file in files { try? FileManager.default.removeItem(at: file) }
            throw error
        }
    }
}

struct ComponentFilePicker: View {
    let workspace: Workspace
    let binding: ComponentJSON
    private var local: Bool { workspace.isLocalMode }
    let metricOnly: Bool
    let current: ComponentJSON
    @Binding var choices: ComponentFileChoices
    @Binding var error: String?
    var attachmentOperations: Set<String>? = nil
    var storageRoles: Set<String>? = nil
    var logs = false
    @ViewState private var owner = WorkspacePresentation()
    @ViewState private var picking: Task<Void, Never>?

    private var sourceAllowed: Bool {
        storageRoles?.contains("source") ?? (attachmentOperations?.contains("attach") != false)
    }
    private var outputAllowed: Bool {
        !logs && (storageRoles?.contains("output") ?? (attachmentOperations?.contains("attachmentsave") != false))
    }

    var body: some View {
        if sourceAllowed || outputAllowed ||
            current["source"] != nil || current["output"] != nil {
            VStack(alignment: .leading, spacing: 10) {
                DesktopSectionHeader(L10n.text("Files on the workspace host"))
                if local {
                    Label(workspace.deviceLabel(workspace.files.board.host), systemImage: workspace.serverDeviceSymbol)
                        .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if metricOnly { metricPicker } else { filePicker }
            }
            .buttonStyle(.desktopFlat)
            .disabled(picking != nil)
            .background { WorkspaceWindowAnchor(owner: owner) }
            .preference(key: SettingsBusyKey.self, value: picking != nil)
            .onDisappear { picking?.cancel(); picking = nil }
        }
    }

    @ViewBuilder private var metricPicker: some View {
        Text(L10n.text("Share one numeric cell with this widget. If the file changes, choose it again and save the widget again."))
            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        if local {
            Button(L10n.text("Choose XLSX workbook…")) { choose("source", folder: false) }
        }
        if let pin = choices.pins["source"] {
            Text(verbatim: pin.name ?? "").desktopUIFont(.callout).textSelection(.enabled)
        }
        if !local || choices.pins["source"] != nil {
            let cell = ComponentCellMetric(sheet:choices.metricSheet,cell:choices.metricCell)
            if choices.remote["source"] != nil {
                SettingsDetail(L10n.text("Worksheet name"), value: choices.metricSheet)
                SettingsDetail(L10n.text("Cell address (for example, A3)"), value: choices.metricCell)
            } else {
                DesktopEditableField(L10n.text("Worksheet name"), text: $choices.metricSheet)
                DesktopEditableField(L10n.text("Cell address (for example, A3)"), text: $choices.metricCell)
            }
            if !cell.isValid {
                Text(L10n.text("Enter the exact worksheet name and one uppercase cell address."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            if !local {
                remoteButton(L10n.text("Choose XLSX workbook…"),role:"source",folder:false,actions:["metric"],metric:cell)
                    .disabled(!cell.isValid)
            }
        }
        if !choices.removed.contains("source"), choices.remote["source"] != nil ||
            (choices.pins["source"] == nil && current["source"]?.strings("actions") == ["metric"]) {
            Text(L10n.text("One cell is authorized.")).desktopUIFont(.callout)
        }
        if !choices.removed.contains("source"), choices.roles.contains("source") || current["source"] != nil {
            Button(current["source"] == nil ? ccText("Clear selection", "清除选择") : L10n.text("Revoke access"), role: .destructive) {
                choices.pins["source"] = nil
                choices.remote["source"] = nil
                if current["source"] != nil { choices.removed.insert("source") }
                choices.metricSheet = ""
                choices.metricCell = ""
            }
        } else if choices.removed.contains("source"), current["source"] != nil {
            Text(ccText("Cell access will be revoked on save.", "保存后将撤销单元格访问权限。"))
                .desktopUIFont(.callout)
        }
    }

    private func remoteButton(_ title: String, role: String, folder: Bool, actions: Set<String>,
                              metric: ComponentCellMetric? = nil) -> some View {
        ResourceChoiceButton(workspace:workspace,title:title) { target in
            ResourceScope(target:target,binding:binding,purpose:role,folder:folder,actions:actions,metric:metric)
        } selected: { choices.accept($0) }
        .disabled(actions.isEmpty)
    }

    @ViewBuilder private var filePicker: some View {
        if sourceAllowed && local {
            SettingsActions {
                Button(L10n.text("Choose file")) { choose("source", folder: false) }
                Button(L10n.text("Choose folder…")) { choose("source", folder: true) }
            }
        }
        selection("source")
        if logs {
            Text(L10n.text("Log access is read-only. A folder also allows listing its files. Select a single file for the widget."))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            if choices.roles.contains("source") {
                Text(choices.actions.sorted().map(ResourceNotice.action).joined(separator: "\n"))
                    .desktopUIFont(.caption)
            }
        } else if sourceAllowed && (choices.pins["source"] != nil || !local) {
            let actions = attachmentOperations == nil && storageRoles == nil ? ["list","read","transfer","update","move","delete"] : ["list","read"]
            if !local {
                Text(L10n.text("Choose access before selecting a new source."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            ForEach(actions, id: \.self) { action in
                Toggle(ResourceNotice.action(action), isOn: Binding(get: { choices.actions.contains(action) }, set: {
                    if $0 { choices.actions.insert(action) } else { choices.actions.remove(action) }
                    if !choices.actions.contains("read") { choices.actions.remove("transfer") }
                })).toggleStyle(.switch)
                    .disabled(choices.remote["source"] != nil || (action == "transfer" && !choices.actions.contains("read")))
            }
        }
        if sourceAllowed && !local {
            SettingsActions {
                remoteButton(L10n.text("Choose file"),role:"source",folder:false,
                             actions:logs ? ComponentLogAccess.actions(folder:false) : choices.actions)
                remoteButton(L10n.text("Choose folder…"),role:"source",folder:true,
                             actions:logs ? ComponentLogAccess.actions(folder:true) : choices.actions)
            }
        }
        if outputAllowed {
            if local {
                Button(L10n.text("Choose output folder for new files…")) { choose("output", folder: true) }
            } else {
                remoteButton(L10n.text("Choose output folder for new files…"),role:"output",folder:true,actions:["create"])
            }
        }
        selection("output")
    }

    @ViewBuilder private func selection(_ role: String) -> some View {
        if !choices.removed.contains(role),
           let label = choices.pins[role].map({ $0.name.map($0.root.appendingPathComponent)?.path ?? $0.root.path })
            ?? choices.remote[role]?.name ?? current[role]?["name"]?.stringValue {
            SettingsDetail(L10n.text(role == "output" ? "Destination" : "Source"), value: label)
            if !choices.roles.contains(role), let granted = current[role]?.strings("actions") {
                Text(granted.map(ResourceNotice.action).joined(separator: "\n")).desktopUIFont(.caption)
            }
            if choices.roles.contains(role) {
                Text(ccText("Save to apply this selection.", "保存后此选择才会生效。")).desktopUIFont(.caption)
            }
            Button(current[role] == nil ? ccText("Clear selection", "清除选择") : L10n.text("Revoke access"), role: .destructive) {
                choices.pins[role] = nil
                choices.remote[role] = nil
                if current[role] != nil { choices.removed.insert(role) }
            }
        } else if choices.removed.contains(role), current[role] != nil {
            Text(role == "source" ? ccText("Source access will be revoked on save.", "保存后将撤销来源访问权限。")
                 : ccText("Output folder access will be revoked on save.", "保存后将撤销输出文件夹访问权限。"))
                .desktopUIFont(.callout)
        }
    }

    private func choose(_ role: String, folder: Bool) {
        guard local, let session = ChatSession(workspace), picking == nil, let parent = owner.window else { return }
        let host = workspace.files.board.host
        let panel = NSOpenPanel()
        if metricOnly {
            panel.message = L10n.text("Share one numeric cell with this widget. If the file changes, choose it again and save the widget again.")
        } else if logs {
            panel.message = L10n.text("Log access is read-only. A folder also allows listing its files. Select a single file for the widget.")
        } else if role == "output" {
            panel.message = L10n.text("Choose output folder for new files…")
        } else {
            panel.message = L10n.text("Choose a source on this Mac. Review file access before saving the connection.")
        }
        panel.canChooseFiles = !folder
        panel.canChooseDirectories = folder
        if metricOnly, let type = UTType(filenameExtension:"xlsx") {
            panel.allowedContentTypes = [type]
            panel.allowsOtherFileTypes = false
        }
        picking = Task {
            defer { picking = nil }
            guard owner.window === parent, await SourcePanel.choose(panel, in: parent),
                  owner.window === parent, let url = panel.url, local,
                  session == ChatSession(workspace), workspace.files.board.host == host else { return }
            do {
                choices.pins[role] = try ComponentFilePin.choose(url, directory: folder)
                choices.removed.remove(role)
                if metricOnly {
                    choices.actions = ["metric"]
                    choices.metricSheet = ""
                    choices.metricCell = ""
                } else if role == "source" {
                    choices.actions = logs ? ComponentLogAccess.actions(folder: folder) : ["list"]
                }
                error = nil
            } catch { self.error = L10n.error(error.localizedDescription) }
        }
    }
}
