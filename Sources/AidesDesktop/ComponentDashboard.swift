import AidesCore
import SwiftUI

/// A separate component lease follows the paired workspace subscription. Checking
/// its lightweight stamp does not load any page or execute a component.
struct AreaDashboard: View {
    let workspace: Workspace
    let area: Area
    @ViewState private var client: ComponentClient
    @ViewState private var selection: String?
    @ViewState private var showingReceipts = false

    init(workspace: Workspace, area: Area) {
        self.workspace = workspace
        self.area = area
        _client = ViewState(initialValue: ComponentClient(workspace: workspace, area: area.id))
    }

    private func available(_ kind: String) -> [ComponentJSON] {
        client.bindings.filter {
            $0.flag("enabled") && $0.text("kind") == kind && $0.items("projects").isEmpty
        }.sorted { ($0["order"]?.intValue ?? 0) < ($1["order"]?.intValue ?? 0) }
    }

    var body: some View {
        let views = available("view")
        let widgets = available("widget")
        VStack(alignment: .leading, spacing: 18) {
            if showingReceipts {
                Button {
                    showingReceipts = false
                } label: {
                    Label(L10n.text("Back"), systemImage: "chevron.left")
                }
            } else if !views.isEmpty || !widgets.isEmpty {
                HStack {
                    if !views.isEmpty {
                        Picker(area.name, selection: $selection) {
                            Text(L10n.text("Dashboard")).tag(String?.none)
                            ForEach(views, id: \.fieldID) { item in
                                let info = client.pagePresentation(item)
                                Text(info.needsReview ? L10n.text("Review required · \(info.label)") : info.label)
                                    .tag(Optional(item.fieldID))
                            }
                        }.lineLimit(1).frame(minWidth: 0, maxWidth: .infinity)
                    }
                    Spacer()
                    Button {
                        showingReceipts = true
                    } label: {
                        Label(L10n.text("Operation receipts"), systemImage: "tray")
                    }.fixedSize()
                }
            }
            if let message = client.message {
                Text(message).foregroundStyle(.secondary)
                Button(L10n.text("Reload")) { Task { await client.refresh(force: true) } }
            } else if showingReceipts {
                if client.revision != nil {
                    ComponentReceipts(client: client).id(client.epoch)
                } else { ProgressView() }
            } else if let selected = views.first(where: { $0.fieldID == selection }) {
                ScrollView { panel(selected, views: views) }
            } else if widgets.isEmpty {
                Text(L10n.text("There is no widgets here yet"))
                    .desktopUIFont(.title2, weight: .bold)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 16, alignment: .top)], spacing: 16) {
                        ForEach(widgets, id: \.fieldID) { item in
                            GroupBox {
                                panel(item, views: views).padding(10)
                                    .frame(minHeight: item.text("size") == "large" ? 300 :
                                        item.text("size") == "small" ? 100 : 180, alignment: .top)
                            }
                        }
                    }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("area-dashboard")
        .task(id: workspace.state.revision) {
            if workspace.isConnected && workspace.connectionError == nil && !workspace.isPreview { await client.refresh() }
        }
        .onChange(of: workspace.isConnected && workspace.connectionError == nil) {
            if !workspace.isConnected || workspace.connectionError != nil { client.invalidate() }
            else { Task { await client.refresh() } }
        }
        .onDisappear { client.invalidate() }
    }

    @ViewBuilder private func panel(_ item: ComponentJSON, views: [ComponentJSON]) -> some View {
        let info = client.pagePresentation(item)
        if info.needsReview {
            VStack(alignment: .leading, spacing: 8) {
                Label(info.label, systemImage: "exclamationmark.triangle").font(.headline)
                Text(ComponentPagePresentation.ReviewRequired().localizedDescription).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ComponentPanel(client: client, binding: item, label: info.label) { target in
                let live = views.filter { !client.pagePresentation($0).needsReview }
                guard let id = ComponentPage.destination(target, from: item, in: live) else { return false }
                selection = id
                return true
            }
            .id(client.epoch.uuidString + item.fieldID)
        }
    }
}

extension ComponentJSON {
    var sourceLabel: String {
        let verified = flag("official") && text("source") == "github"
        let origin = text("source") == "github" ? text("repository") : L10n.text("Local")
        return [verified ? L10n.text("Official") : L10n.text("Community"), origin, String(fieldID.prefix(8))]
            .joined(separator: " · ")
    }
}

private struct ComponentPanel: View {
    let client: ComponentClient
    let binding: ComponentJSON
    let label: String
    let navigate: (String) -> Bool
    @ViewState private var page: ComponentPage?
    @ViewState private var form = ComponentActionForm()
    @ViewState private var data = [String: ComponentJSON]()
    @ViewState private var message: String?
    @ViewState private var waiting: ComponentJSON?
    @ViewState private var busy = false
    @ViewState private var work: Task<Void, Never>?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(page?.title ?? binding.fieldName).font(.title2).bold()
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button { launch { form.result = nil; await refresh() } } label: {
                    Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
                }.labelStyle(.iconOnly).disabled(busy || waiting != nil)
            }
            Text(label).font(.caption).foregroundStyle(.secondary)
            if let message { Text(message).foregroundStyle(.orange).textSelection(.enabled) }
            if let page {
                if !page.sources.isEmpty && !busy && message == nil &&
                    data.values.allSatisfy({ ComponentPage.rows($0).isEmpty }) {
                    Text(page.content["emptyState"]?.stringValue ?? L10n.text("No results")).foregroundStyle(.secondary)
                }
                ComponentRenderer(page: page, data: data, state: $form.fields, result: form.result,
                                  perform: perform, navigate: open)
                    .disabled(busy || waiting != nil)
                if let output = form.result {
                    ComponentResult(output: output)
                }
                if let target = page.content["target"]?.stringValue {
                    Button(L10n.text("Open view")) { open(target) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .alert(L10n.text("Aides · Review operation"), isPresented: Binding(get: { waiting != nil },
            set: { if !$0 { waiting = nil } }), presenting: waiting) { approval in
            Button(L10n.text("Allow once")) { resolve(approval, allow: true) }
            Button(L10n.text("Deny"), role: .cancel) { resolve(approval, allow: false) }
        } message: { approval in
            Text(label + "\n" + approval.text("summary"))
        }
        .task {
            await refresh()
            guard binding.text("kind") == "widget", let seconds = page?.content["refresh"]?.intValue, seconds > 0 else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(min(86400, max(60, seconds)))) } catch { break }
                if phase == .active, !busy, waiting == nil { await refresh() }
            }
        }
        .onDisappear { work?.cancel(); work = nil }
    }

    private func launch(_ operation: @escaping @MainActor () async -> Void) {
        guard !busy else { return }
        work?.cancel()
        work = Task { await operation() }
    }

    private func open(_ target: String) {
        if !navigate(target) { message = L10n.text("Choose a compatible view in Area Settings.") }
    }

    private func refresh() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await client.pageRequest("page", binding: binding)
            let loaded = try ComponentPage(result["page"] ?? .null, assets: result["assets"]?.objectValue ?? [:])
            if page == nil {
                form.fields = loaded.content["state"] ?? .object([:])
                for (key, value) in binding["configuration"]?.objectValue ?? [:] {
                    form.fields = form.fields.updating(key, value)
                }
            }
            page = loaded
            message = nil
            var fresh = [String: ComponentJSON]()
            for source in loaded.sources {
                let response = try await invoke(source, row: .null, readOnly: true)
                guard try process(response) else { return }
                fresh[source.fieldID] = response["data"] ?? .null
            }
            data = fresh
            if fresh.values.contains(where: { $0.flag("partial") }) {
                message = L10n.text("Some results are incomplete.")
            }
        } catch {
            guard !Task.isCancelled else { return }
            data = [:]
            form.result = nil
            message = [page?.content["errorState"]?.stringValue, L10n.error(error.localizedDescription)]
                .compactMap { $0 }.joined(separator: "\n")
        }
    }

    private func invoke(_ action: ComponentJSON, row: ComponentJSON, readOnly: Bool) async throws -> ComponentJSON {
        let input = try readOnly ? ComponentPage.parameters(action, state: form.fields, row: row)
            : form.begin(action, row: row, data: data)
        return try await client.pageRequest("invoke", binding: binding, fields: [
            "operation": .string(action.text("operation")),
            "input": input,
            "requestID": .string(UUID().uuidString), "readOnly": .bool(readOnly)
        ])
    }

    private func perform(_ id: String, row: ComponentJSON) {
        guard let action = page?.action(id) else { return }
        launch { await apply { try await invoke(action, row: row, readOnly: false) } }
    }

    private func resolve(_ approval: ComponentJSON, allow: Bool) {
        guard let id = approval["approval"] else { return }
        launch {
            await apply { try await client.pageRequest("approve", binding: binding,
                fields: ["approval": id, "allow": .bool(allow)]) }
        }
    }

    private func apply(_ operation: () async throws -> ComponentJSON) async {
        busy = true
        let submitted = form.fields
        message = nil
        do {
            let response = try await operation()
            busy = false
            form.result = nil
            if try process(response) {
                if submitted == form.fields { form.result = response["data"] }
                await refresh()
            }
        } catch {
            busy = false
            form.result = nil
            if !Task.isCancelled { message = L10n.error(error.localizedDescription) }
        }
    }

    private func process(_ response: ComponentJSON) throws -> Bool {
        switch response.text("status") {
        case "ok", "success", "empty": return true
        case "waiting" where !response.text("approval").isEmpty && !response.text("summary").isEmpty:
            waiting = response
        case "denied": break
        case "unknown": form.result = nil; message = L10n.text("Delivery is unconfirmed. Check the destination before retrying.")
        default:
            throw ServerError.response(status: 400, message: response["message"]?.stringValue ?? L10n.text("Operation unavailable."))
        }
        return false
    }
}

/// Responses are data. Only the declared page can create controls and actions.
private struct ComponentResult: View {
    let output: ComponentJSON

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text("Result")).font(.headline)
            if output.flag("partial") { Text(L10n.text("Some results are incomplete.")).foregroundStyle(.orange) }
            if let code = output["exitCode"]?.intValue, let text = output["output"]?.stringValue {
                Text(L10n.text("Exit code · \(code)")).foregroundStyle(.secondary)
                ScrollView([.horizontal,.vertical]) {
                    Text(text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                }.frame(maxHeight: 250)
            } else if let items = output["records"]?.arrayValue ?? output["items"]?.arrayValue {
                if output["records"] != nil {
                    Text(L10n.text("Review \(items.count) records before saving."))
                    proposalSummary
                }
                if items.isEmpty { Text(L10n.text("No results")).foregroundStyle(.secondary) }
                ForEach(items.indices.prefix(500), id: \.self) { index in
                    let fields = items[index].objectValue ?? [:]
                    ForEach(fields.keys.sorted().prefix(24), id: \.self) { field in
                        LabeledContent(field, value: fields[field]?.printable ?? "").textSelection(.enabled)
                    }
                    Divider()
                }
                DisclosureGroup(L10n.text("JSON")) { Text(output.prettyJSON).textSelection(.enabled) }
            } else {
                Text(output.printable).textSelection(.enabled).font(.callout)
            }
        }
    }

    @ViewBuilder private var proposalSummary: some View {
        if let duplicates = output["duplicates"]?.intValue, duplicates > 0 {
            Text(L10n.text("Skipped duplicates · \(duplicates)"))
        }
        let conflicts = output.strings("conflicts")
        if !conflicts.isEmpty {
            Text(L10n.text("Conflicting IDs · \(conflicts.joined(separator: ", "))"))
                .foregroundStyle(.orange).textSelection(.enabled)
        }
    }
}
