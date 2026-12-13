import AidesCore
import AppKit
import SwiftUI

struct ComponentSettings: View {
    let workspace: Workspace
    var areaID: UUID?
    var projectID: UUID?
    @ViewState private var catalog: ComponentCatalog?
    @ViewState private var selection: String?
    @ViewState private var error: String?
    @ViewState private var busy = false
    @ViewState private var uninstall: ComponentManifest?
    @ViewState private var pending: ImportConfirmation?

    private struct ImportConfirmation {
        let batch: LocalImport
        let binding: UUID?
        let name: String
    }

    var body: some View {
        Form {
            if let error { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            if let catalog {
                if areaID == nil {
                    Section {
                        Button(L10n.text("Import or update component…")) { pick(nil) }
                            .disabled(!workspace.isLocalMode)
                        Text(L10n.text("Choose a folder on the host Mac. Only declarative files are supported."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Section {
                        Picker(L10n.text("Add Components"), selection: $selection) {
                            Text(L10n.text("Choose a component")).tag(String?.none)
                            ForEach(catalog.packages) { Text($0.name).tag(Optional($0.id)) }
                        }
                    }
                }
                if catalog.packages.isEmpty { Text(L10n.text("No components added")) }
                ForEach(catalog.invalid, id: \.self) { id in
                    Text(id + " · " + L10n.text("Invalid package. Reinstall it.")).foregroundStyle(.orange)
                }
                ForEach(catalog.packages) { package in
                    if areaID == nil || selection == package.id ||
                        catalog.bindings.contains(where: { $0.area == areaID && $0.component == package.id }) {
                        packageSection(package, catalog)
                    }
                }
            } else if error == nil { ProgressView() }
            Button(L10n.text("Reload")) { Task { await reload() } }
        }
        .formStyle(.grouped)
        .disabled(busy)
        .task { await reload() }
        .alert(L10n.text("Uninstall component?"), isPresented: Binding(get: { uninstall != nil },
            set: { if !$0 { uninstall = nil } }), presenting: uninstall) { package in
                Button(L10n.text("Uninstall"), role: .destructive) { edit(.uninstall(package.id, affected(package))) }
                Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { package in
            Text(L10n.text("Bindings and imported copies will be removed. Original files are kept.") + "\n" + names(package))
        }
        .alert(L10n.text("Import selected folder?"), isPresented: Binding(get: { pending != nil },
            set: { if !$0 { pending = nil } }), presenting: pending) { item in
                Button(L10n.text("Import")) { stage(item) }
                Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { item in
            Text(importSummary(item))
        }
    }

    private func importSummary(_ item: ImportConfirmation) -> String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(item.batch.bytes), countStyle: .file)
        let files = L10n.text("files")
        let excluded = L10n.text("Excluded links, unsupported or oversized items")
        return "\(item.name) · \(item.batch.files.count) \(files) · \(size)\n\(excluded) · \(item.batch.skipped)"
    }

    private func affected(_ package: ComponentManifest) -> [UUID] {
        Array(Set((catalog?.bindings ?? []).filter { $0.component == package.id }.map(\.area)))
    }

    private func names(_ package: ComponentManifest) -> String {
        workspace.state.areas.filter { affected(package).contains($0.id) }.map(\.name).joined(separator: ", ")
    }

    private func packageSection(_ package: ComponentManifest, _ catalog: ComponentCatalog) -> some View {
        Section(package.name + " · " + package.version) {
            if areaID == nil {
                Text(L10n.text("Host Mac") + " · " + package.id).foregroundStyle(.secondary)
                if !names(package).isEmpty { Text(names(package)) }
            }
            ForEach(package.entries.indices, id: \.self) { index in
                let (kind, entry) = package.entries[index]
                let category = kind == .skill ? "Skills" : kind == .connector ? "Connectors" : "Views"
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.lookup(category) + (kind == .widget ? " · Widget" : "") + " · " + entry.name)
                    if let description = entry.description { Text(description).foregroundStyle(.secondary).font(.callout) }
                    if kind == .view || kind == .widget {
                        Text(L10n.text("Rendering unavailable")).foregroundStyle(.secondary)
                    } else if let areaID {
                        if let binding = catalog.bindings.first(where: {
                            $0.component == package.id && $0.entry == entry.id && $0.kind == kind && $0.area == areaID
                        }) {
                            controls(binding, entry, catalog)
                        } else if projectID == nil {
                            Button(L10n.text("Enable")) { edit(.bind(.init(area: areaID, component: package.id, kind: kind, entry: entry.id))) }
                        }
                    }
                }
            }
            if areaID == nil { Button(L10n.text("Uninstall…"), role: .destructive) { uninstall = package } }
        }
    }

    @ViewBuilder private func controls(_ binding: ComponentBinding, _ entry: ComponentEntry, _ catalog: ComponentCatalog) -> some View {
        if let projectID {
            Text(binding.projects.isEmpty || binding.projects.contains(projectID) ? L10n.text("Available to this project") : L10n.text("Excluded"))
            Text(L10n.text("Change project access in Area Settings.")).foregroundStyle(.secondary)
        } else {
            Toggle(L10n.text("Enabled"), isOn: flag(binding, \.enabled))
            if binding.kind == .skill {
                Toggle(L10n.text("Manual only"), isOn: flag(binding, \.manual)).disabled((entry.description ?? "").isEmpty)
                ForEach(entry.requires ?? [], id: \.self) { dep in
                    if !catalog.bindings.contains(where: {
                        $0.component == binding.component && $0.area == binding.area && $0.enabled &&
                        $0.kind == .connector && "connector:" + $0.entry == dep
                    }) { Text(L10n.text("Missing dependency") + " · " + dep).foregroundStyle(.orange) }
                }
            } else {
                Button(L10n.text("Import library folder…")) { pick(binding.id) }
                    .disabled(!binding.enabled || !workspace.isLocalMode)
                ForEach(catalog.documents.filter { $0.binding == binding.id }) { doc in
                    HStack {
                        Text(doc.name).lineLimit(2)
                        Spacer()
                        Button(L10n.text("Remove copy"), role: .destructive) { edit(.deleteDocument(doc.id)) }
                    }
                }
            }
            Toggle(L10n.text("Eligible for cloud approval"), isOn: flag(binding, \.eligible))
            DisclosureGroup(L10n.text("Limit to projects")) {
                Text(L10n.text("No selection allows the whole Area.")).font(.caption)
                ForEach(workspace.state.projects.filter { $0.areaID == binding.area }) { project in
                    Toggle(project.name, isOn: Binding(get: { binding.projects.contains(project.id) }, set: { on in
                        var copy = binding
                        copy.projects.removeAll { $0 == project.id }
                        if on { copy.projects.append(project.id) }
                        edit(.bind(copy))
                    }))
                }
            }
            Button(L10n.text("Remove binding and copies"), role: .destructive) { edit(.remove(binding.id)) }
        }
    }

    private func flag(_ binding: ComponentBinding, _ key: WritableKeyPath<ComponentBinding, Bool>) -> Binding<Bool> {
        Binding(get: { binding[keyPath: key] }, set: { on in
            var copy = binding
            copy[keyPath: key] = on
            edit(.bind(copy))
        })
    }

    private func reload() async {
        do {
            catalog = try await workspace.authenticated().get(["context", "components"])
            error = nil
        } catch { self.error = L10n.error(error.localizedDescription) }
    }

    private func edit(_ change: ComponentChange) {
        guard let catalog else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                self.catalog = try await workspace.authenticated().post(["context", "components"],
                    body: ComponentEdit(catalog.revision, change))
                error = nil
            } catch { self.error = L10n.error(error.localizedDescription) }
        }
    }

    private func pick(_ binding: UUID?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.resolvesAliases = false
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            Task {
                do {
                    let batch = try await Task.detached { try LocalImport(at: url, documents: binding != nil) }.value
                    pending = ImportConfirmation(batch: batch, binding: binding, name: url.lastPathComponent)
                } catch { self.error = L10n.error(error.localizedDescription) }
            }
        }
    }

    private func stage(_ item: ImportConfirmation) {
        Task {
            do {
                guard workspace.isLocalMode, try workspace.authenticated().endpoint.isLoopback else { throw ServerError.invalidAddress }
                let directory: URL
                if let preview = workspace.previewHost { directory = preview }
                else { directory = URL(fileURLWithPath: try await LocalService.run("workspace-location")) }
                let id = UUID()
                try await Task.detached { try item.batch.stage(in: directory, id: id) }.value
                edit(item.binding.map { .importFiles($0, id) } ?? .install(id))
            } catch { self.error = L10n.error(error.localizedDescription) }
        }
    }
}
