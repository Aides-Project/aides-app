import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ComponentDataSettings: View {
    let client: ComponentClient
    let revision: Int
    @Binding var confirmation: ComponentConfirmation?
    @Binding var error: String?
    @ViewState private var detail: DatasetDetail?
    @ViewState private var loading = false

    private struct DatasetDetail: Identifiable {
        var id: String
        var title: String
        var text: String
    }

    var body: some View {
        Section(L10n.text("Workspace data")) {
            ForEach(client.datasets, id: \.fieldID) { dataset in
                VStack(alignment: .leading, spacing: 8) {
                    Text(dataset.fieldName + " · " + String(dataset.fieldID.prefix(8))).font(.headline)
                    if let manager = client.installations.first(where: { $0.fieldID == dataset.text("manager") }) {
                        Text(manager.packageLabel).font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(L10n.text("No managing component")).font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button(L10n.text("View")) { export(dataset, preview: true) }
                        Menu(L10n.text("Export")) {
                            Button("JSON") { export(dataset) }
                            Button("CSV") { export(dataset, format: "csv") }
                        }
                        Menu(L10n.text("Change manager")) {
                            ForEach(client.installations.filter { !$0.flag("invalid") }, id: \.fieldID) { item in
                                Button(item.packageLabel) {
                                    confirmation = ComponentConfirmation(title: L10n.text("Change manager?"),
                                        summary: dataset.fieldName + "\n" + item.packageLabel + "\n" +
                                            L10n.text("The previous manager will lose write access."),
                                        button: L10n.text("Change manager")) {
                                        try await client.change("transfer", ["dataset": .string(dataset.fieldID),
                                            "installation": .string(item.fieldID)], at: revision)
                                    }
                                }
                            }
                        }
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
                }
            }
            Button(L10n.text("Restore from JSON…")) { restore() }
        }
        .disabled(loading)
        .sheet(item: $detail) { dataset in
            VStack(alignment: .leading) {
                Text(dataset.title).font(.title2)
                ScrollView { Text(dataset.text).textSelection(.enabled).font(.system(.callout, design: .monospaced)) }
                Button(L10n.text("Done")) { detail = nil }.keyboardShortcut(.cancelAction)
            }.padding().frame(width: 480, height: 470)
        }
        .onChange(of: client.epoch) { detail = nil }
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
