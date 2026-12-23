import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ComponentFileChoices {
    var pins: [String:ComponentFilePin] = [:]
    var actions: Set<String> = ["list"]
    var removed = Set<String>()
    var metricSheet = ""
    var metricCell = ""
    var metric: ComponentCellMetric? {
        guard actions == ["metric"], pins["source"] != nil else { return nil }
        return ComponentCellMetric(sheet:metricSheet, cell:metricCell)
    }
    var changed: Bool { !pins.isEmpty || !removed.isEmpty }

    func stage(_ value: ComponentJSON, in root: URL) throws -> (ComponentJSON, [URL]) {
        guard let area = UUID(uuidString: value.text("area")), let resource = value.strings("resources").first,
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
    let local: Bool
    let metricOnly: Bool
    let current: ComponentJSON
    @Binding var choices: ComponentFileChoices
    @Binding var error: String?
    var attachmentOperations: Set<String>? = nil
    var storageRoles: Set<String>? = nil
    var logs = false

    private var sourceAllowed: Bool {
        storageRoles?.contains("source") ?? (attachmentOperations?.contains("attach") != false)
    }
    private var outputAllowed: Bool {
        !logs && (storageRoles?.contains("output") ?? (attachmentOperations?.contains("attachmentsave") != false))
    }

    var body: some View {
        if sourceAllowed || outputAllowed ||
            current["source"] != nil || current["output"] != nil {
            Text(L10n.text("Files on the workspace host")).desktopUIFont(.headline)
            if metricOnly { metricPicker } else { filePicker }
        }
    }

    @ViewBuilder private var metricPicker: some View {
        Text(L10n.text("Share one numeric cell with this widget. If the file changes, choose it again and save the widget again."))
            .desktopUIFont(.caption).foregroundStyle(.secondary)
        Button(L10n.text("Choose XLSX workbook…")) { choose("source", folder: false) }
            .disabled(!local)
        if !local {
            Text(L10n.text("Choose the workbook and cell on the host Mac.")).desktopUIFont(.caption)
        }
        if let pin = choices.pins["source"] {
            Text(verbatim: pin.name ?? "").desktopUIFont(.callout).textSelection(.enabled)
            TextField("", text: $choices.metricSheet).accessibilityLabel(L10n.text("Worksheet name"))
                .desktopInput(label: L10n.text("Worksheet name"))
            TextField("", text: $choices.metricCell).accessibilityLabel(L10n.text("Cell address (for example, A3)"))
                .desktopInput(label: L10n.text("Cell address (for example, A3)"))
            if choices.metric?.isValid == false {
                Text(L10n.text("Enter the exact worksheet name and one uppercase cell address."))
                    .desktopUIFont(.caption).foregroundStyle(.secondary)
            }
        } else if !choices.removed.contains("source"), current["source"]?.strings("actions") == ["metric"] {
            Text(L10n.text("One cell is authorized.")).desktopUIFont(.callout)
        }
        if !choices.removed.contains("source"), choices.pins["source"] != nil || current["source"] != nil {
            Button(L10n.text("Revoke access"), role: .destructive) {
                choices.pins["source"] = nil
                choices.removed.insert("source")
                choices.metricSheet = ""
                choices.metricCell = ""
            }
        }
    }

    @ViewBuilder private var filePicker: some View {
        if storageRoles != nil && !local {
            Text(L10n.text("Choose upload files and download folders on the host Mac.")).desktopUIFont(.caption)
        }
        if sourceAllowed {
            HStack {
                Button(L10n.text("Choose file")) { choose("source", folder: false) }
                Button(L10n.text("Choose folder…")) { choose("source", folder: true) }
            }.disabled(!local)
        }
        selection("source")
        if logs {
            Text(L10n.text("Read logs only on the workspace host. A folder also allows listing its files. Select a single file for the widget."))
                .desktopUIFont(.caption).foregroundStyle(.secondary)
            if choices.pins["source"] != nil {
                Text(choices.actions.sorted().map { L10n.lookup(title($0)) }.joined(separator: " · "))
                    .desktopUIFont(.caption)
            }
        } else if choices.pins["source"] != nil {
            let actions = attachmentOperations == nil && storageRoles == nil ? ["list","read","transfer","update","move","delete"] : ["list","read"]
            ForEach(actions, id: \.self) { action in
                Toggle(L10n.lookup(title(action)), isOn: Binding(get: { choices.actions.contains(action) }, set: {
                    if $0 { choices.actions.insert(action) } else { choices.actions.remove(action) }
                    if !choices.actions.contains("read") { choices.actions.remove("transfer") }
                })).toggleStyle(.switch)
                    .disabled(action == "transfer" && !choices.actions.contains("read"))
            }
        }
        if outputAllowed {
            Button(L10n.text("Choose output folder for new files…")) { choose("output", folder: true) }
                .disabled(!local)
        }
        selection("output")
    }

    private func title(_ action: String) -> String {
        switch action {
        case "list": "List files"
        case "read": "Read file contents"
        case "transfer": "Allow transfers to paired devices"
        case "update": "Edit original files"
        case "move": "Move original files"
        case "delete": "Remove original files"
        case "create": "Create new files"
        default: ""
        }
    }

    @ViewBuilder private func selection(_ role: String) -> some View {
        if !choices.removed.contains(role),
           let label = choices.pins[role].map({ $0.name.map($0.root.appendingPathComponent)?.path ?? $0.root.path })
            ?? current[role]?["name"]?.stringValue {
            Text(verbatim: logs && !local ? L10n.text("Configured on the host") : label)
                .desktopUIFont(.caption).textSelection(.enabled)
            if choices.pins[role] == nil, let granted = current[role]?.strings("actions") {
                Text(granted.map { L10n.lookup(title($0)) }.joined(separator: " · ")).desktopUIFont(.caption)
            }
            Button(L10n.text("Revoke access"), role: .destructive) {
                choices.pins[role] = nil
                choices.removed.insert(role)
            }
        }
    }

    private func choose(_ role: String, folder: Bool) {
        let panel = NSOpenPanel()
        panel.resolvesAliases = false
        panel.canChooseFiles = !folder
        panel.canChooseDirectories = folder
        if metricOnly, let type = UTType(filenameExtension:"xlsx") {
            panel.allowedContentTypes = [type]
            panel.allowsOtherFileTypes = false
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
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
