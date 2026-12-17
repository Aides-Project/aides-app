import AidesCore
import SwiftUI

extension EnvironmentValues {
    @Entry var reviewOfficialComponent: Binding<OfficialInstallRequest?> = .constant(nil)
}

struct OfficialInstallSheet: View {
    let workspace: Workspace
    let target: OfficialInstallRequest
    let openArea: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var client: ComponentClient
    @ViewState private var review: OfficialReview?
    @ViewState private var busy = false
    @ViewState private var error: String?
    @ViewState private var finished = false

    init(workspace: Workspace, target: OfficialInstallRequest, openArea: @escaping (UUID) -> Void) {
        self.workspace = workspace
        self.target = target
        self.openArea = openArea
        _client = ViewState(initialValue: ComponentClient(workspace: workspace, area: nil))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeading(review?.entry?.fieldName ?? target.id, description: L10n.text("Official catalog"))
            if let error { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            if let review {
                if finished {
                    Label(L10n.text("Installed"), systemImage: "checkmark.circle")
                    Text(L10n.text("Choose an Area to set up entries, resources and permissions."))
                    if workspace.state.areas.isEmpty {
                        Text(L10n.text("Create an Area, then open Area Settings → Components.")).foregroundStyle(.secondary)
                    } else {
                        Menu(L10n.text("Open Area Settings")) {
                            ForEach(workspace.state.areas) { area in
                                Button(area.name) { dismiss(); openArea(area.id) }
                            }
                        }
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(review.statusLabel).font(.headline)
                            if review.index.flag("cached") {
                                Text(L10n.error(review.index.text("reason"))).foregroundStyle(.orange)
                                Text(L10n.text("Catalog issued at \(review.index.text("issuedAt"))")).font(.caption)
                            }
                            LabeledContent(L10n.text("App Server"), value: workspace.address)
                            LabeledContent(L10n.text("Workspace"), value: review.index.text("workspaceID"))
                            if let item = review.entry { details(item) }
                        }
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Text(L10n.text("Installation grants no access. Choose resources and permissions in Area Settings."))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                if !finished { Button(L10n.text("Reload")) { Task { await load() } }.disabled(busy) }
                Spacer()
                Button(finished ? L10n.text("Done") : L10n.text("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(client.busy)
                if let review, let request = review.request, !finished {
                    Button(review.actionLabel) {
                        Task { await confirm(request, revision: review.revision) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)
                }
            }
        }
        .padding(24)
        .frame(width: 560)
        .frame(height: finished ? 252 : 504)
        .interactiveDismissDisabled(client.busy)
        .task { await load() }
        .onDisappear { client.invalidate() }
    }

    @ViewBuilder
    private func details(_ item: ComponentJSON) -> some View {
        Text(item.text("description"))
        HStack {
            if let url = AidesSite.source(item.text("repository")) {
                Link(item.text("repository"), destination: url)
            }
            Spacer()
            if let url = AidesSite.marketplace(item.fieldID) { Link(L10n.text("Marketplace"), destination: url) }
        }
        LabeledContent(L10n.text("Version"), value: item.text("version"))
        LabeledContent(L10n.text("Requires Aides"), value: item.text("minAidesVersion"))
        if let id = review?.request?["installation"]?.stringValue {
            LabeledContent(L10n.text("Installation"), value: id)
            Text(L10n.text("Updating pauses affected bindings until you review them.")).foregroundStyle(.orange)
        }
        Text("SHA-256 · " + item.text("digest")).font(.caption)
        Divider()
        Text(L10n.text("Entries")).font(.headline)
        ForEach(Array(item.items("entries").enumerated()), id: \.offset) { _, entry in
            Text(L10n.lookup(entry.text("kind").capitalized) + " · " + entry.fieldID)
        }
        if !item.items("capabilities").isEmpty {
            Text(L10n.text("Capabilities and permissions")).font(.headline)
            ForEach(Array(item.items("capabilities").enumerated()), id: \.offset) { _, op in
                VStack(alignment: .leading, spacing: 4) {
                    Text([op.text("connector"), op.text("operation"), op.text("adapter")].joined(separator: " · "))
                    Text(op.strings("effects").joined(separator: ", ") + " · " + op.strings("availability").joined(separator: ", "))
                    let scope = op.strings("resources") + ["connection", "destination", "program"].compactMap { op[$0]?.stringValue }
                    if !scope.isEmpty { Text(scope.joined(separator: " · ")) }
                }
                .font(.callout)
            }
        }
    }

    private func load() async {
        guard !busy, let device = workspace.deviceID else { return }
        busy = true
        defer { busy = false }
        error = nil
        review = nil
        await client.refresh(force: true)
        guard let revision = client.revision else { error = client.message; return }
        do {
            let index = try await client.request("index")
            review = try OfficialReview(index: index, target: target, device: device, installations: client.installations, revision: revision)
        } catch is CancellationError { return }
        catch { self.error = L10n.error(error.localizedDescription) }
    }

    private func confirm(_ request: ComponentClient.Payload, revision: Int) async {
        guard !busy, !finished, review?.request == request else { return }
        busy = true
        defer { busy = false }
        do {
            try await client.change("install", request, at: revision)
            finished = true
        } catch is CancellationError { return }
        catch {
            // A changed target or an uncertain transport result requires another read.
            // Never replay the POST or leave a stale confirmation button enabled.
            self.error = L10n.error(error.localizedDescription)
            review = nil
        }
    }
}

extension OfficialReview {
    var actionLabel: String {
        switch status {
        case "repair": L10n.text("Repair")
        case "available": L10n.text("Update")
        default: L10n.text("Install")
        }
    }

    var statusLabel: String {
        switch status {
        case "installable": L10n.text("Ready to install")
        case "installed": L10n.text("Installed")
        case "repair": L10n.text("Repair this installation")
        case "available": L10n.text("Update available")
        case "withdrawn": L10n.text("No longer listed. Your existing data is unchanged.")
        case "incompatible": L10n.text("Update the App Server before installing this version.")
        case "offline": L10n.text("Offline catalog · Read only")
        case "unlisted": L10n.text("This component is not in the official catalog.")
        default: L10n.text("Update paused. Check the repository owner and release integrity.")
        }
    }
}
