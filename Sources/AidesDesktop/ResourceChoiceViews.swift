import AidesCore
import SwiftUI
import UniformTypeIdentifiers

enum ResourceNotice {
    static func message(_ failure: Error) -> String {
        switch failure {
        case ServerError.response(404, _):
            L10n.text("Update Aides on the workspace host to choose resources from this device.")
        case ServerError.response(403, _):
            L10n.text("Device or resource access is unavailable. Check pairing and permissions.")
        case ServerError.response(409, _):
            L10n.text("The selection expired or changed. Review the resource and choose again.")
        case is CancellationError, is URLError:
            L10n.text("Connection interrupted. Reconnect to the same workspace and retry.")
        default:
            L10n.text("Aides could not verify the selection. Check file access and try again.")
        }
    }

    static func action(_ action: String) -> String {
        switch action {
        case "list": L10n.text("List files")
        case "read": L10n.text("Read file contents")
        case "transfer": L10n.text("Allow transfers to paired devices")
        case "update": L10n.text("Edit original files")
        case "move": L10n.text("Move original files")
        case "delete": L10n.text("Remove original files")
        case "create": L10n.text("Create new files")
        case "metric": L10n.text("One numeric cell")
        default: L10n.text("Unknown")
        }
    }
}

struct ResourceDevices: View {
    let workspace: Workspace
    let requester: UUID?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(L10n.text("Requested by") + " · " + workspace.deviceLabel(requester), systemImage: "person")
            if let target = workspace.files.board.host {
                Label(L10n.text("Resource device") + " · " + workspace.deviceLabel(target), systemImage: "desktopcomputer")
            } else {
                Text(L10n.text("The workspace host has not registered yet. Open Aides there and retry."))
                    .foregroundStyle(DesktopWarning())
            }
        }.desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
    }
}

private struct ResourceSummary: View {
    let workspace: Workspace
    let row: ComponentJSON

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            let area = workspace.state.areas.first { $0.id.uuidString == row.text("area") }
            Text(verbatim: L10n.text("Area") + " · " + (area?.name ?? row.text("area")))
            if row.text("purpose") == "projectEdit" {
                let project = workspace.state.projects.first { $0.id.uuidString == row.text("project") }
                Text(verbatim: L10n.text("Project file changes") + " · " + (project?.name ?? row.text("project")))
                if row.flag("folder") {
                    Text(L10n.text("Select the bound project folder for new files only. Existing files cannot be read or replaced with this selection."))
                } else {
                    Text(L10n.text("Select a file directly inside this project. The requester can preview changes, renaming or deletion."))
                }
                Text(L10n.text("Preview allows the host to read these files and share the review with paired devices for up to 24 hours. Nothing is sent to the model. Writing requires a separate decision."))
            } else if let platform = ProjectPlatform(rawValue: row.text("platform")) {
                let project = workspace.state.projects.first { $0.id.uuidString == row.text("project") }
                Text(verbatim: L10n.text("Project") + " · " + (project?.name ?? row.text("project")) + " · check.sh")
                Text(L10n.text(platform.label))
                if row.flag("canReport") { Text(L10n.text("New reports allowed")) }
            } else {
                Text(verbatim: L10n.text("Connector") + " · " + row.text("entry") + " · " + String(row.text("installation").prefix(8)))
                if let id = row["connection"]?.stringValue {
                    Text(verbatim: L10n.text("Account") + " · " + String(id.prefix(8)))
                }
                if !row.items("projects").isEmpty {
                    let projects = row.strings("projects").map { id in
                        workspace.state.projects.first { $0.id.uuidString == id }?.name ?? id
                    }
                    Text(verbatim: L10n.text("Limit to projects") + " · " + projects.joined(separator: ", "))
                }
                if let resource = row["resource"]?.stringValue { Text(verbatim: resource) }
                if let sheet = row["sheet"]?.stringValue { Text(verbatim: sheet + " · " + row.text("cell")) }
                if !row.items("actions").isEmpty {
                    Text(row.strings("actions").map(ResourceNotice.action).joined(separator: " · "))
                }
            }
        }.desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
    }
}

struct ResourceChoiceButton: View {
    let workspace: Workspace
    let title: String
    let scope: (UUID) -> ResourceScope
    let selected: (ReadyResource) -> Void
    private struct Request: Identifiable {
        let id: ChatSession
        let scope: ResourceScope
    }
    @ViewState private var request: Request?

    var body: some View {
        Button(title) {
            guard let session = ChatSession(workspace), let host = workspace.files.board.host else { return }
            request = Request(id: session, scope: scope(host))
        }
        .disabled(workspace.files.board.host == nil || ChatSession(workspace) == nil)
        .sheet(item: $request) { item in
            ResourceChoiceSheet(workspace: workspace, session: item.id, scope: item.scope, selected: selected)
        }
    }
}

private struct ResourceChoiceSheet: View {
    let workspace: Workspace
    let session: ChatSession
    let scope: ResourceScope
    let selected: (ReadyResource) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var available = [ResourceOption]()
    @ViewState private var failure: String?
    @ViewState private var pending: UUID?
    @ViewState private var busy = false
    @ViewState private var retry = UUID()
    @ViewState private var closed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(scope.folder ? L10n.text("Choose folder…") : L10n.text("Choose file")).desktopUIFont(.title2)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ResourceDevices(workspace: workspace, requester: session.device)
                    ResourceSummary(workspace: workspace, row: scope.fields)
                    if let failure {
                        Text(failure).foregroundStyle(DesktopWarning())
                        Button(L10n.text("Retry")) { retry = UUID() }
                    } else if pending != nil {
                        ProgressView(L10n.text("Waiting for the host selection…")).controlSize(.small)
                        Text(L10n.text("On the resource Mac, open Aides → Settings → Devices. Select the item in the system dialog and allow access if macOS asks. Return here to review and save."))
                    } else if busy {
                        ProgressView().controlSize(.small)
                    } else {
                        if !available.isEmpty {
                            DesktopSectionHeader(L10n.text("Within the authorized scope"))
                            ForEach(available) { option in
                                Button(option.name + " · " + String(option.id.uuidString.prefix(8))) {
                                    begin(reuse: option.id)
                                }
                            }
                        }
                        Text(L10n.text("For a new location, use the system picker on the Mac that holds the files. Only a selection reference returns here."))
                        Button(L10n.text("Request a new selection…")) { begin(reuse: nil) }
                            .accessibilityIdentifier("resource-request")
                    }
                }.frame(maxWidth:.infinity,alignment:.leading).fixedSize(horizontal:false,vertical:true)
            }
            Button(L10n.text("Cancel"),role:.cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
        }.padding(20).frame(width:460,height:440)
        .interactiveDismissDisabled(busy)
        .task(id: retry) {
            failure = nil
            if pending == nil {
                busy = true
                defer { busy = false }
                do {
                    let reply = try await send(scope.request("available"))
                    guard reply["items"]?.arrayValue != nil else { throw ServerError.invalidResponse }
                    available = reply.items("items").compactMap { ResourceOption($0,folder:scope.folder,metric:scope.fields["sheet"] != nil) }
                } catch ServerError.response(400, _) where scope.purpose == "projectEdit" {
                    failure = L10n.text("Update Aides on the workspace host to choose resources from this device.")
                } catch { failure = ResourceNotice.message(error) }
            }
        }
        .task(id: Poll(id:pending, retry:retry)) {
            guard let pending else { return }
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for:.seconds(2))
                    let reply = try await send(.object(["op":.string("status"), "id":.string(pending.uuidString)]))
                    if try receive(reply, expected:pending) { return }
                }
            } catch { if !Task.isCancelled { failure = ResourceNotice.message(error) } }
        }
        .onDisappear {
            closed = true
            if let pending { workspace.cancelResource(id: pending, target: scope.target, session: session) }
        }
    }

    private struct Poll: Equatable { let id: UUID?; let retry: UUID }

    private func send(_ body: ComponentJSON) async throws -> ComponentJSON {
        try await workspace.resourceChoice(body,session:session,target:scope.target)
    }

    private func begin(reuse: UUID?) {
        guard !busy, pending == nil else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                if let reuse, scope.purpose == "projectEdit" {
                    let resume = ComponentJSON.object(["op": .string("status"), "id": .string(reuse.uuidString)])
                    _ = try receive(try await send(resume), expected: reuse)
                } else {
                    _ = try receive(try await send(scope.request("start",reuse:reuse)), expected:nil)
                }
            }
            catch { failure = ResourceNotice.message(error) }
        }
    }

    private func receive(_ reply: ComponentJSON, expected: UUID?) throws -> Bool {
        guard let requester = session.device else { throw CancellationError() }
        let id = try scope.check(reply,requester:requester,expected:expected)
        guard !closed else {
            workspace.cancelResource(id:id,target:scope.target,session:session)
            return true
        }
        switch reply.text("status") {
        case "pending":
            pending = id
            return false
        case "ready":
            let ready = try ReadyResource(reply,scope:scope,requester:requester,expected:id)
            pending = nil
            selected(ready)
            dismiss()
        case "cancelled", "rejected":
            pending = nil
            failure = L10n.text("The selection was declined or cancelled. No access was granted.")
        default: throw ServerError.invalidResponse
        }
        return true
    }
}

extension Workspace {
    func cancelResource(id: UUID, target: UUID, session: ChatSession) {
        Task {
            _ = try? await resourceChoice(.object(["op":.string("cancel"), "id":.string(id.uuidString)]),
                                          session:session,target:target)
        }
    }
}

/// Only visible while the user is looking at Devices on the hosting Mac.
/// Unsolicited requests never pop up a panel over the user's work.
struct HostResourceRequests: View {
    let workspace: Workspace
    @ViewState private var prompts = [ResourcePrompt]()
    @ViewState private var busy: UUID?
    @ViewState private var failure: String?
    @ViewState private var refresh = UUID()
    private var session: ChatSession? {
        guard workspace.isLocalMode, !workspace.isPreview, workspace.deviceID == workspace.files.board.host
        else { return nil }
        return ChatSession(workspace)
    }

    var body: some View {
        if let session, let host = session.device {
            Section {
                if prompts.isEmpty && failure == nil {
                    Text(L10n.text("No pending resource requests.")).desktopUIFont(.callout).foregroundStyle(.secondary)
                }
                if let failure {
                    Text(failure).foregroundStyle(DesktopWarning())
                    Button(L10n.text("Retry")) { self.failure = nil; refresh = UUID() }
                }
                ForEach(prompts.filter { $0.target == host }) { prompt in
                    VStack(alignment:.leading,spacing:10) {
                        ResourceDevices(workspace:workspace,requester:prompt.requester)
                        ResourceSummary(workspace:workspace,row:prompt.row)
                        Text(L10n.text("Select the requested item on this Mac. The requesting device will review and save the selection."))
                            .desktopUIFont(.caption).foregroundStyle(.secondary)
                        SettingsActions {
                            Button(prompt.folder ? L10n.text("Choose folder…") : L10n.text("Choose file")) {
                                handle(prompt,session:session,select:true)
                            }.accessibilityIdentifier("resource-select")
                            Button(L10n.text("Decline"),role:.destructive) { handle(prompt,session:session,select:false) }
                        }.disabled(busy != nil)
                    }
                }
            } header: {
                DesktopSectionHeader(L10n.text("Resource requests"))
            }
            .task(id: Refresh(session:session,token:refresh)) {
                while !Task.isCancelled {
                    do {
                        let reply = try await workspace.resourceChoice(.object(["op":.string("list")]),session:session,target:host)
                        prompts = reply.items("items").compactMap { ResourcePrompt($0,host:host) }
                    } catch {
                        guard !Task.isCancelled else { return }
                        prompts = []
                        failure = ResourceNotice.message(error)
                        return
                    }
                    do { try await Task.sleep(for:.seconds(4)) } catch { return }
                }
            }
        }
    }

    private struct Refresh: Equatable { let session: ChatSession; let token: UUID }

    private func handle(_ prompt: ResourcePrompt, session: ChatSession, select: Bool) {
        guard busy == nil else { return }
        busy = prompt.id
        failure = nil
        Task {
            defer { busy = nil; refresh = UUID() }
            do {
                var body = ComponentJSON.object(["op":.string(select ? "select" : "reject"),"id":.string(prompt.id.uuidString)])
                var staged: URL?
                defer { if let staged { try? FileManager.default.removeItem(at:staged) } }
                if select {
                    let panel = NSOpenPanel()
                    if prompt.row.text("purpose") == "projectEdit" {
                        panel.message = L10n.text("Select for preview only. Writing requires a separate decision.")
                    }
                    panel.canChooseFiles = !prompt.folder
                    panel.canChooseDirectories = prompt.folder
                    panel.canCreateDirectories = false
                    panel.resolvesAliases = false
                    if prompt.metric, let type = UTType(filenameExtension:"xlsx") {
                        panel.allowedContentTypes = [type]
                        panel.allowsOtherFileTypes = false
                    }
                    guard await panel.begin() == .OK, let url = panel.url else { return }
                    guard self.session == session else { throw CancellationError() }
                    let root = try await workspace.componentHandoff().appending(path:"Context")
                    guard self.session == session else { throw CancellationError() }
                    let token = UUID()
                    staged = try prompt.stage(url,ticket:token,root:root)
                    body = body.updating("ticket",.string(token.uuidString))
                }
                _ = try await workspace.resourceChoice(body,session:session,target:prompt.target)
                prompts.removeAll { $0.id == prompt.id }
            } catch { failure = ResourceNotice.message(error) }
        }
    }
}

extension Workspace {
    func discardResource(_ old: ReadyResource?) {
        guard let old, old.requester == deviceID, let session = ChatSession(self) else { return }
        cancelResource(id: old.id, target: old.scope.target, session: session)
    }
}
