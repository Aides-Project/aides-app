import AidesCore
import SwiftUI
import UniformTypeIdentifiers

enum ResourceNotice {
    static func message(_ failure: Error) -> String {
        switch failure {
        case ServerError.response(404, _), ServerError.response(426, _):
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

    static func prompts(_ reply: ComponentJSON, host: UUID, peer: Bool = false) throws -> [ResourcePrompt] {
        guard let items = reply["items"]?.arrayValue else { throw ServerError.invalidResponse }
        let prompts = items.compactMap { ResourcePrompt($0, host: host) }
        guard !peer || prompts.allSatisfy({ $0.row.text("purpose") == "projectEditFolder" }),
              items.count == prompts.count, Set(prompts.map(\.id)).count == items.count
        else { throw ServerError.invalidResponse }
        return prompts
    }

    static func options(_ reply: ComponentJSON, scope: ResourceScope) throws -> [ResourceOption] {
        guard let items = reply["items"]?.arrayValue else { throw ServerError.invalidResponse }
        let options = items.compactMap { ResourceOption($0, folder: scope.folder, metric: scope.fields["sheet"] != nil) }
        guard items.count == options.count, Set(options.map(\.id)).count == items.count
        else { throw ServerError.invalidResponse }
        return options
    }

    static func title(_ option: ResourceOption, among options: [ResourceOption]) -> String {
        let matches = options.filter { $0.name.caseInsensitiveCompare(option.name) == .orderedSame }
        guard matches.count > 1 else { return option.name }
        return option.name + " [" + shortID(option.id, among: matches.map(\.id)) + "]"
    }

    static func shortID(_ id: UUID, among peers: [UUID]) -> String {
        let common = peers.filter { $0 != id }.map { id.uuidString.commonPrefix(with: $0.uuidString).count }.max() ?? 0
        return String(id.uuidString.prefix(max(8, common + 1)))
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
    var resourceDevice: UUID? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingsDetail(L10n.text("Requested by"), value: workspace.deviceLabel(requester))
            if let target = resourceDevice ?? workspace.files.board.host {
                SettingsDetail(L10n.text("Resource device"), value: workspace.deviceLabel(target))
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
            SettingsDetail(L10n.text("Area"), value: area?.name ?? row.text("area"))
            if row.text("purpose") == "projectEditFolder",
               let access = try? ProjectEditAccess.selection(row["access"]) {
                let project = workspace.state.projects.first { $0.id.uuidString == row.text("project") }
                SettingsDetail(L10n.text("Project"), value: project?.name ?? row.text("project"))
                Text(access.selectionSummary)
                if !access.exclusions.isEmpty {
                    SettingsDetail(ccText("Excluded paths", "排除路径"), value: access.exclusions.joined(separator: "\n"))
                }
            } else if row.text("purpose") == "projectEdit" {
                let project = workspace.state.projects.first { $0.id.uuidString == row.text("project") }
                SettingsDetail(L10n.text("Project file changes"), value: project?.name ?? row.text("project"))
                if row.flag("folder") {
                    Text(L10n.text("Select the bound project folder for new files only. Existing files cannot be read or replaced with this selection."))
                } else {
                    Text(L10n.text("Select a file directly inside this project. The requester can preview changes, renaming or deletion."))
                }
                Text(L10n.text("Preview allows the host to read these files and share the review with paired devices for up to 24 hours. Nothing is sent to the model. Writing requires a separate decision."))
            } else if let platform = ProjectPlatform(rawValue: row.text("platform")) {
                let project = workspace.state.projects.first { $0.id.uuidString == row.text("project") }
                SettingsDetail(L10n.text("Project"), value: project?.name ?? row.text("project"))
                Text(verbatim: "check.sh").desktopCodeFont()
                Text(L10n.text(platform.label))
                if row.flag("canReport") { Text(L10n.text("New reports allowed")) }
            } else {
                SettingsDetail(L10n.text("Connector"), value: row.text("entry"))
                if let id = row["connection"]?.stringValue {
                    SettingsDetail(ccText("Account connection ID", "账户连接编号"), value: String(id.prefix(8)))
                }
                if !row.items("projects").isEmpty {
                    let projects = row.strings("projects").map { id in
                        workspace.state.projects.first { $0.id.uuidString == id }?.name ?? id
                    }
                    SettingsDetail(L10n.text("Limit to projects"), value: projects.joined(separator: ccText(", ", "、")))
                }
                if let resource = row["resource"]?.stringValue { SettingsDetail(L10n.text("Source"), value: resource) }
                if let sheet = row["sheet"]?.stringValue {
                    SettingsDetail(L10n.text("Worksheet name"), value: sheet)
                    SettingsDetail(ccText("Cell", "单元格"), value: row.text("cell"))
                }
                if !row.items("actions").isEmpty {
                    DesktopSectionHeader(ccText("Requested access", "请求的访问范围"))
                    ForEach(row.strings("actions"), id: \.self) { action in
                        Text(ResourceNotice.action(action))
                    }
                }
                DisclosureGroup(ccText("Connection details", "连接详情")) {
                    SettingsDetail(ccText("Installation ID", "安装编号"), value: row.text("installation"))
                    if let id = row["connection"]?.stringValue {
                        SettingsDetail(ccText("Account connection ID", "账户连接编号"), value: id)
                    }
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
        let id = UUID()
        let session: ChatSession
        let host: UUID
        let scope: ResourceScope
    }
    @ViewState private var request: Request?
    @ViewState private var local: Request?
    @ViewState private var failure: String?
    @ViewState private var owner = WorkspacePresentation()
    private var currentScope: ResourceScope? { workspace.files.board.host.map(scope) }

    var body: some View {
        Button(title) {
            guard let session = ChatSession(workspace), let host = workspace.files.board.host else { return }
            let next = Request(session: session, host: host, scope: scope(host))
            failure = nil
            if next.scope.purpose == "projectEditFolder", session.device == next.scope.target {
                local = next
            } else {
                request = next
            }
        }
        .buttonStyle(.desktopFlat)
        .background { WorkspaceWindowAnchor(owner: owner).allowsHitTesting(false) }
        .disabled(workspace.files.board.host == nil || ChatSession(workspace) == nil || local != nil)
        .preference(key: SettingsBusyKey.self, value: request != nil || local != nil)
        .onChange(of: ChatSession(workspace)) { local = nil; failure = nil }
        .onChange(of: currentScope) {
            if let local, local.scope != currentScope { self.local = nil }
            failure = nil
        }
        .task(id: local?.id) {
            guard let local else { return }
            defer { if self.local?.id == local.id { self.local = nil } }
            do { try await chooseEditFolder(local) }
            catch {
                guard local.session == ChatSession(workspace), !Task.isCancelled else { return }
                failure = ResourceNotice.message(error)
            }
        }
        .sheet(item: $request) { item in
            ResourceChoiceSheet(workspace: workspace, session: item.session, host: item.host, scope: item.scope, selected: selected)
                .onChange(of: currentScope, initial: true) {
                    if currentScope != item.scope { request = nil }
                }
        }
        if let failure { Text(failure).desktopUIFont(.callout).foregroundStyle(DesktopWarning()) }
    }

    /// A resource Mac can answer its own request without switching to Devices.
    /// Still require the same server-issued request and native pin.
    private func chooseEditFolder(_ item: Request) async throws {
        let session = item.session, target = item.scope.target
        func current() -> Bool {
            !Task.isCancelled && session == ChatSession(workspace) && workspace.canChooseEditFolderHere &&
                local?.id == item.id && session.device == target && workspace.files.board.host == item.host
        }
        guard current(), let parent = owner.window, parent === NSApp.keyWindow else { throw CancellationError() }
        let root = workspace.isLocalMode ? try await workspace.componentHandoff().appending(path: "Context") : nil
        guard current() else { throw CancellationError() }
        let reply = try await workspace.resourceChoice(item.scope.request("start"), session: session, target: target)
        let id = try item.scope.check(reply, requester: target)
        var consumed = false
        defer {
            if !consumed { workspace.cancelResource(id: id, target: target, session: session) }
        }
        guard current(), owner.window === parent, NSApp.keyWindow === parent, let prompt = ResourcePrompt(reply, host: target)
        else { throw ServerError.invalidResponse }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.message = try ProjectEditAccess.selection(reply["access"]).selectionSummary
        guard await SourcePanel.choose(panel, in: parent), let url = panel.url else { return }
        guard current(), owner.window === parent else { throw CancellationError() }
        var staged: URL?
        defer { if let staged { try? FileManager.default.removeItem(at: staged) } }
        let body: ComponentJSON
        if let root {
            let token = UUID()
            staged = try prompt.stage(url, ticket: token, root: root)
            body = .object(["op": .string("select"), "id": .string(id.uuidString),
                            "ticket": .string(token.uuidString)])
        } else {
            body = try await prompt.savePeerChoice(url, workspace: workspace, session: session) {
                current() && owner.window === parent
            }
        }
        let response = try await workspace.resourceChoice(body, session: session, target: target)
        guard current(), owner.window === parent else { throw CancellationError() }
        let ready = try ReadyResource(response, scope: item.scope, requester: target, expected: id)
        consumed = true
        selected(ready)
    }
}

private struct ResourceChoiceSheet: View {
    let workspace: Workspace
    let session: ChatSession
    let host: UUID
    let scope: ResourceScope
    let selected: (ReadyResource) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var available = [ResourceOption]()
    @ViewState private var failure: String?
    @ViewState private var pending: UUID?
    @ViewState private var listing = true
    @ViewState private var starting = false
    @ViewState private var retry = UUID()
    @ViewState private var closed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            DesktopSectionHeader(scope.folder ? L10n.text("Choose folder…") : L10n.text("Choose file"))
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ResourceDevices(workspace: workspace, requester: session.device, resourceDevice: scope.target)
                    ResourceSummary(workspace: workspace, row: scope.fields)
                    if let failure {
                        Text(failure).foregroundStyle(DesktopWarning())
                        Button(L10n.text("Retry")) { retry = UUID() }
                    } else if pending != nil {
                        ProgressView(ccText("Waiting for the resource Mac…", "正在等待资源所在的 Mac 选择…")).controlSize(.small)
                        Text(L10n.text("On the resource Mac, open Aides → Settings → Devices. Select the item in the system dialog and allow access if macOS asks. Return here to review and save."))
                    } else if listing || starting {
                        ProgressView().controlSize(.small)
                    } else {
                        if !available.isEmpty {
                            DesktopSectionHeader(L10n.text("Within the authorized scope"))
                            ForEach(available) { option in
                                Button(ResourceNotice.title(option, among: available)) {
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
            Divider()
            Button(L10n.text("Cancel"), role: .cancel, action: close)
                .keyboardShortcut(.cancelAction).disabled(starting)
        }
        .desktopUIFont(.body).privacySensitive().padding(18)
        .managementSheetSize(SourcePanel.size(height: 460))
        .onChange(of: current, initial: true) {
            if !current { close() }
        }
        // Leaving while a ticket is live would ask the host to cancel it.
        // Allow browsing (including discovery) to close, require explicit
        // Cancel once an actual selection has been requested.
        .interactiveDismissDisabled(starting || pending != nil)
        .modalBackdropDismiss(disabled: starting || pending != nil || closed) {
            guard !starting, pending == nil else { return }
            close()
        }
        .task(id: retry) {
            guard current, !closed else { return }
            failure = nil
            if pending == nil {
                listing = true
                defer { listing = false }
                do {
                    let reply = try await send(scope.request("available"))
                    guard current, !closed, !Task.isCancelled else { return }
                    available = try ResourceNotice.options(reply, scope: scope)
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
            } catch {
                guard !Task.isCancelled, self.pending == pending else { return }
                if case ServerError.response(409, _) = error {
                    // A stale ticket can never become valid again. Retry must
                    // rediscover the scope, not poll the dead request forever.
                    self.pending = nil
                    available = []
                }
                failure = ResourceNotice.message(error)
            }
        }
        .onDisappear {
            closed = true
            if let pending { workspace.cancelResource(id: pending, target: scope.target, session: session) }
        }
    }

    private var current: Bool {
        session == ChatSession(workspace) && workspace.files.board.host == host &&
            (scope.target == host || scope.purpose == "projectEditFolder")
    }

    private struct Poll: Equatable { let id: UUID?; let retry: UUID }

    private func send(_ body: ComponentJSON) async throws -> ComponentJSON {
        try await workspace.resourceChoice(body,session:session,target:scope.target)
    }

    private func close() {
        guard !closed else { return }
        closed = true
        dismiss()
    }

    private func begin(reuse: UUID?) {
        guard current, !closed, !listing, !starting, pending == nil else { return }
        starting = true
        Task {
            defer { starting = false }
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
        guard current, !closed, !Task.isCancelled else {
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
            failure = reply.text("status") == "rejected"
                ? ccText("The resource Mac declined the request. Access is unchanged.", "资源所在的 Mac 已拒绝请求。访问权限未改变。")
                : ccText("Selection cancelled. Access is unchanged.", "选择已取消。访问权限未改变。")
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

/// Only visible while the user is looking at Devices on the resource Mac.
/// Unsolicited requests never pop up a panel over the user's work.
struct HostResourceRequests: View {
    let workspace: Workspace
    @ViewState private var prompts = [ResourcePrompt]()
    @ViewState private var checked = false
    @ViewState private var operation: Task<Void, Never>?
    @ViewState private var panelOwner = WorkspacePresentation()
    @ViewState private var busy: UUID?
    @ViewState private var failure: String?
    @ViewState private var refresh = UUID()
    private var session: ChatSession? {
        guard !workspace.isPreview, workspace.canChooseEditFolderHere
        else { return nil }
        return ChatSession(workspace)
    }

    var body: some View {
        if let session, let host = session.device {
            Section {
                if !checked && failure == nil {
                    ProgressView().controlSize(.small)
                } else if prompts.isEmpty && failure == nil {
                    Text(L10n.text("No pending resource requests.")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                if let failure {
                    Text(failure).foregroundStyle(DesktopWarning())
                    Button(L10n.text("Retry")) { self.failure = nil; checked = false; refresh = UUID() }
                        .buttonStyle(.desktopFlat)
                }
                ForEach(prompts.filter { $0.target == host }) { prompt in
                    VStack(alignment:.leading,spacing:10) {
                        ResourceDevices(workspace:workspace,requester:prompt.requester,resourceDevice:prompt.target)
                        ResourceSummary(workspace:workspace,row:prompt.row)
                        Text(L10n.text("Select the requested item on this Mac. The requesting device will review and save the selection."))
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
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
            .background { WorkspaceWindowAnchor(owner: panelOwner).allowsHitTesting(false) }
            .preference(key: SettingsBusyKey.self, value: busy != nil)
            .onDisappear { invalidate() }
            .onChange(of: session) { invalidate() }
            .task(id: Refresh(session:session,token:refresh)) {
                while !Task.isCancelled {
                    do {
                        let reply = try await workspace.resourceChoice(.object(["op":.string("list")]),session:session,target:host)
                        try Task.checkCancellation()
                        guard self.session == session else { return }
                        prompts = try ResourceNotice.prompts(reply, host: host, peer: !workspace.isLocalMode)
                        checked = true
                        if let busy, !prompts.contains(where: { $0.id == busy }) { operation?.cancel() }
                    } catch {
                        guard !Task.isCancelled else { return }
                        prompts = []
                        checked = false
                        failure = ResourceNotice.message(error)
                        return
                    }
                    do { try await Task.sleep(for:.seconds(4)) } catch { return }
                }
            }
        }
    }

    private struct Refresh: Equatable { let session: ChatSession; let token: UUID }

    private func invalidate() {
        operation?.cancel()
        operation = nil
        busy = nil
        prompts = []
        checked = false
        failure = nil
    }

    private func check(_ prompt: ResourcePrompt, session: ChatSession) async throws {
        try Task.checkCancellation()
        guard self.session == session, busy == prompt.id else { throw CancellationError() }
        let list = try await workspace.resourceChoice(.object(["op":.string("list")]), session:session, target:prompt.target)
        try Task.checkCancellation()
        guard prompt.isPending(in: list) else { throw ServerError.response(status: 409, message: "") }
    }

    private func handle(_ prompt: ResourcePrompt, session: ChatSession, select: Bool) {
        guard busy == nil, self.session == session, session.device == prompt.target else { return }
        let parent = panelOwner.window
        busy = prompt.id
        failure = nil
        operation = Task {
            defer {
                if self.session == session, busy == prompt.id {
                    busy = nil
                    operation = nil
                    refresh = UUID()
                }
            }
            do {
                try await check(prompt, session: session)
                var body = ComponentJSON.object(["op":.string("reject"),"id":.string(prompt.id.uuidString)])
                var staged: URL?
                defer { if let staged { try? FileManager.default.removeItem(at:staged) } }
                if select {
                    guard let parent, parent === NSApp.keyWindow else { return }
                    let panel = NSOpenPanel()
                    let requester = workspace.deviceLabel(prompt.requester)
                    let purpose: String
                    if prompt.row.text("purpose") == "projectEditFolder" {
                        purpose = try ProjectEditAccess.selection(prompt.row["access"]).selectionSummary
                    } else if prompt.row.text("purpose") == "projectEdit" {
                        purpose = L10n.text("Select for preview only. Writing requires a separate decision.")
                    } else {
                        purpose = L10n.text("Select the requested item on this Mac. The requesting device will review and save the selection.")
                    }
                    panel.message = ccText("Requested by \(requester)", "来自 \(requester) 的请求") + "\n" + purpose
                    panel.canChooseFiles = !prompt.folder
                    panel.canChooseDirectories = prompt.folder
                    if prompt.metric, let type = UTType(filenameExtension:"xlsx") { panel.allowedContentTypes = [type] }
                    let root = workspace.isLocalMode ? try await workspace.componentHandoff().appending(path:"Context") : nil
                    guard self.session == session, busy == prompt.id, panelOwner.window === parent, NSApp.keyWindow === parent else { throw CancellationError() }
                    guard await SourcePanel.choose(panel, in: parent), let url = panel.url else { return }
                    try Task.checkCancellation()
                    guard self.session == session, busy == prompt.id, panelOwner.window === parent else { throw CancellationError() }
                    if let root {
                        let token = UUID()
                        staged = try prompt.stage(url,ticket:token,root:root)
                        try await check(prompt, session: session)
                        body = body.updating("op",.string("select")).updating("ticket",.string(token.uuidString))
                    } else {
                        body = try await prompt.savePeerChoice(url, workspace: workspace, session: session) {
                            self.session == session && busy == prompt.id && prompts.contains { $0.row == prompt.row }
                        }
                    }
                }
                _ = try await workspace.resourceChoice(body,session:session,target:prompt.target)
                if !Task.isCancelled { prompts.removeAll { $0.id == prompt.id } }
            } catch {
                if !Task.isCancelled, self.session == session { failure = ResourceNotice.message(error) }
            }
        }
    }
}

extension ResourcePrompt {
    /// Resolve a new paired selection only on the device that just showed
    /// the native picker. No host handoff, path or pin crosses the network.
    @MainActor func savePeerChoice(_ url: URL, workspace: Workspace, session: ChatSession,
                                   current: () -> Bool) async throws -> ComponentJSON {
        func validate() throws {
            guard !Task.isCancelled, current(), session == ChatSession(workspace),
                  !workspace.isLocalMode, workspace.canChooseEditFolderHere,
                  session.device == target, row.text("purpose") == "projectEditFolder"
            else { throw CancellationError() }
        }
        try validate()
        let pin = try ComponentFilePin.choose(url, directory: true)
        let list = try await workspace.resourceChoice(.object(["op": .string("list")]), session: session, target: target)
        try validate()
        guard isPending(in: list) else { throw ServerError.response(status: 409, message: "") }
        let name = try await workspace.files.saveRemoteEditFolder(url, for: self, expected: pin)
        try validate()
        guard name.utf8.elementsEqual(url.lastPathComponent.utf8) else { throw ServerError.invalidResponse }
        return try remoteChoice(name: name)
    }

    /// A new snapshot must contain the same pending request, not merely a
    /// matching display label or the most recent request from the same Mac.
    func isPending(in list: ComponentJSON) -> Bool {
        let matches = list.items("items").filter { $0.fieldID == row.fieldID }
        return matches.count == 1 && matches.first == row
    }
}

extension Workspace {
    func discardResource(_ old: ReadyResource?) {
        guard let old, old.requester == deviceID, let session = ChatSession(self) else { return }
        cancelResource(id: old.id, target: old.scope.target, session: session)
    }
}

private extension ProjectEditAccess {
    @MainActor var selectionSummary: String {
        let modeLabel = switch mode {
        case .readOnly: ccText("Read only", "只读")
        case .ask: ccText("Ask before each edit", "每次询问")
        case .direct: ccText("Allow direct edits to ordinary text", "允许直接编辑普通文本")
        }
        let scope = recursive ? ccText("Include subfolders", "包含子文件夹") : ccText("This folder only", "仅此文件夹")
        let note = ccText("After saving, all paired devices can request access for this project. This does not authorize running scripts.",
                          "保存后，所有已配对设备都能在本项目中请求访问。此授权不允许运行脚本。")
        var lines = [modeLabel, scope]
        if mode != .readOnly {
            lines.append(operations.map { operation in
                switch operation {
                case .create: ccText("Create", "新建")
                case .modify: ccText("Edit", "修改")
                case .move: ccText("Move", "移动")
                case .delete: ccText("Delete", "删除")
                }
            }.joined(separator: ccText(", ", "、")))
            if mode == .direct {
                lines.append(ccText("Moves, deletions and risky changes still require review or are blocked.",
                                    "移动、删除和高风险改动仍需复核或会被阻止。"))
            }
        }
        lines.append(note)
        return lines.joined(separator: "\n")
    }
}
