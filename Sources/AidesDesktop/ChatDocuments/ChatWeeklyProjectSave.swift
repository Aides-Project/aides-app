import AidesCore
import SwiftUI

/// A local Save As panel cannot grant a project write. Pin the actual project
/// grant and immutable report revision, then let the host decide on review.
struct WeeklyProjectSave {
    let folder: ProjectEditFolderState
    let report: ArtifactDescriptor

    func request(name: String, id: UUID) -> WeeklyReportProjectRequest? {
        guard folder.available, let binding = folder.binding, binding.version == ProjectEditBinding.currentVersion,
              (try? binding.access.validate()) != nil, binding.access.allows(.create, path: name),
              report.format == .markdown, report.access.areaID == folder.area,
              report.expiresAt.map({ $0 > .now }) ?? true else { return nil }
        let request = WeeklyReportProjectRequest(id: id, report: report.access, digest: report.sha256,
                                                project: folder.project, binding: binding.revision,
                                                target: binding.target, name: name)
        return request.valid ? request : nil
    }

    enum Outcome: Equatable {
        case saved, review, conflict, blocked, unknown

        static func verify(_ result: ProjectEditResults, for request: WeeklyReportProjectRequest) -> Self {
            guard request.valid, result.revision > 0, result.project == request.project,
                  result.area == request.report.areaID, result.chat == request.report.chatID,
                  result.target == request.target, result.binding == request.binding,
                  result.files.count == 1, let file = result.files.first, file.kind == .create,
                  file.name.utf8.elementsEqual(request.name.utf8), file.destination == nil,
                  file.directoryPaths == nil, file.action == .apply, !file.undone else { return .unknown }
            switch file.status {
            case .verified: return result.reviews.isEmpty ? .saved : .unknown
            case .pending:
                guard result.reviews.count == 1, let review = result.reviews.first,
                      review.id == file.operation, review.action == .apply, review.expires > .now,
                      review.selected == [file.id] else { return .unknown }
                return .review
            case .conflict: return .conflict
            case .denied, .failed, .unavailable, .skipped: return .blocked
            case .unknown, .dispatched: return .unknown
            }
        }

        var message: String {
            switch self {
            case .saved: fileLabel("New file verified. See this chat for changes and undo.",
                                   "新文件已核验。可在本对话查看改动和撤销。")
            case .review: fileLabel("Review the pending change in this chat before the file can be created.",
                                    "请回到本对话复核待处理的改动，通过后才会新建文件。")
            case .conflict: fileLabel("The target changed or the name is in use. Check the folder and filename.",
                                      "目标已变化或文件名已被占用，请核对文件夹和文件名。")
            case .blocked: fileLabel("Couldn’t save. Check access to the report and project folder.",
                                     "未能保存，请检查报告和项目文件夹的访问权限。")
            case .unknown: fileLabel("The result is unconfirmed. Check this chat and the target Mac before trying again.",
                                     "结果待核实，请先查看本对话并核对目标设备，避免重复提交。")
            }
        }
    }
}

struct ChatWeeklyProjectSave: View {
    let context: ChatBlockContext
    let title: String
    let preview: ChatWeeklyExport?
    let download: @MainActor () async throws -> ArtifactDownload
    @ViewState private var opened: ProjectEditFolderContext?

    var body: some View {
        if let project = context.chat.projectID, let area = context.chat.areaID {
            Button(preview == nil ? fileLabel("Save original to project…", "原版存入项目…")
                                  : fileLabel("Save preview to project…", "预览存入项目…"),
                   systemImage: "folder.badge.plus") {
                opened = ProjectEditFolderContext(context.workspace, project: project, area: area, chat: context.chat.id)
            }
            .buttonStyle(.desktopFlat)
            .disabled(context.workspace.isPreview || context.workspace.isWorking)
            .accessibilityIdentifier(preview == nil ? "chat-weekly-project" : "chat-weekly-preview-project")
            .onChange(of: preview?.selection) { opened = nil }
            .sheet(item: $opened) { scope in
                WeeklyProjectSheet(context: context, scope: scope, preview: preview, download: download,
                                   suggestedName: title + (preview == nil ? "" : fileLabel(" - Preview", " - 预览")) + ".md")
            }
        }
    }
}

private struct WeeklyProjectSheet: View {
    let context: ChatBlockContext
    let scope: ProjectEditFolderContext
    let preview: ChatWeeklyExport?
    let download: @MainActor () async throws -> ArtifactDownload
    let suggestedName: String
    @Environment(\.dismiss) private var dismiss
    @ViewState private var name = ""
    @ViewState private var folder: ProjectEditFolderState?
    @ViewState private var prepared: WeeklyProjectSave?
    @ViewState private var outcome: WeeklyProjectSave.Outcome?
    @ViewState private var busy = false
    @ViewState private var loading = false
    @ViewState private var exit = ChatSheetExit()
    @ViewState private var failed = false
    @ViewState private var managing = false
    @ViewState private var identifier = UUID()
    @ViewState private var active = true

    private var workspace: Workspace { context.workspace }
    private var current: Bool {
        active && context.isCurrent && (preview?.isCurrent ?? true) && scope.current(in: workspace)
    }
    private var eligible: Bool {
        guard let folder, folder.available, let binding = folder.binding else { return false }
        return binding.access.operations.contains(.create) && binding.access.operations.contains(.delete)
    }

    var body: some View {
        SourceForm(height: 448) {
            DesktopSectionHeader(fileLabel("Save to project", "存入项目"))
            if current, let project = workspace.project(for: context.chat) {
                SettingsDetail(fileLabel("Project", "项目"), value: SidebarName.project(project, in: workspace.state.projects))
                if let binding = folder?.binding {
                    SettingsDetail(L10n.text("Resource device"), value: workspace.deviceLabel(binding.target))
                    SettingsDetail(fileLabel("Folder", "文件夹"), value: binding.folder)
                }
                if let outcome {
                    SettingsDetail(fileLabel("Filename", "文件名"), value: name)
                    Text(outcome.message).accessibilityIdentifier("chat-weekly-project-result")
                } else if failed {
                    Text(fileLabel("Couldn’t verify the destination. Check access and the connection to the target Mac.",
                                   "无法核实目标，请检查授权及目标设备连接。")).foregroundStyle(DesktopWarning())
                } else if eligible {
                    destination
                } else if folder != nil {
                    Text(fileLabel("Choose an available project folder that allows creating and undoing files.",
                                   "请选择可用且允许新建和撤销文件的项目文件夹。"))
                    Button(fileLabel("Manage project file access…", "管理项目文件权限…")) { managing = true }
                }
            }
        } actions: {
            if busy { ProgressView().controlSize(.small) }
            Button(L10n.text("Close")) { exit.request(dismiss) }.keyboardShortcut(.cancelAction).disabled(busy && !loading)
            if failed {
                Button(L10n.text("Retry")) { Task { await load() } }.disabled(busy)
            } else if outcome == nil, eligible {
                if let prepared {
                    let request = prepared.request(name: name, id: identifier)
                    let needsReview = folder?.binding?.access.mode == .ask
                    Button(needsReview ? fileLabel("Submit for review", "提交复核") : fileLabel("Create file", "新建文件")) {
                        guard let request, !busy else { return }
                        busy = true
                        Task { await submit(request) }
                    }
                    .disabled(request == nil || !current || busy || workspace.isWorking)
                    .buttonStyle(.desktopFlatProminent)
                    .accessibilityIdentifier("chat-weekly-project-create")
                } else if preview != nil {
                    Button(fileLabel("Prepare preview version", "生成预览版本")) {
                        busy = true
                        Task { await prepare() }
                    }
                    .disabled(!current || busy || !validName)
                    .accessibilityIdentifier("chat-weekly-project-version")
                }
            }
        }
        .managementSheetSize(SourcePanel.size(width: 500, height: 465))
        .chatSheetExit($exit, dirty: outcome == nil && name != suggestedName,
                       blocked: managing || (busy && !loading))
        .onChange(of: current, initial: true) { if !current { dismiss() } }
        .sheet(isPresented: $managing, onDismiss: { Task { await load() } }) {
            ProjectEditFolderSheet(workspace: workspace, context: scope)
        }
        .task { name = suggestedName; await load() }
        .onDisappear { active = false }
    }

    private var validName: Bool {
        name.lowercased().hasSuffix(".md") && (try? ProjectRelativePath(name).components.count) == 1 &&
            folder?.binding?.access.allows(.create, path: name) == true
    }

    @ViewBuilder private var destination: some View {
        TextField("", text: $name).desktopInput(label: fileLabel("Filename", "文件名"))
            .accessibilityIdentifier("chat-weekly-project-name").disabled(busy)
        if !validName {
            Text(fileLabel("Enter a permitted .md filename without a folder path.",
                           "请输入授权范围内的 .md 文件名，不含目录。")).foregroundStyle(DesktopWarning())
        }
        if let report = prepared?.report {
            SettingsDetail(fileLabel("Report version", "报告版本"), value: String(report.access.reference.revision))
                .task(id: report.expiresAt) {
                    guard let expiry = report.expiresAt else { return }
                    while expiry > .now {
                        do { try await Task.sleep(for: .seconds(min(60, max(0, expiry.timeIntervalSinceNow)))) }
                        catch { return }
                    }
                    if !Task.isCancelled, outcome == nil, !busy { failed = true }
                }
        } else if preview != nil {
            Text(fileLabel("Prepare a separate workspace version first. This won’t write to the project.",
                           "先在工作区生成独立版本，此步不会写入项目。"))
        }
        Text(folder?.binding?.access.mode == .ask
             ? fileLabel("Creates a new file only after review in this chat. Existing files are kept.",
                         "需在本对话中复核后才会新建文件。已有文件会保留。")
             : fileLabel("Creates a new file without replacing existing files. If review is needed, continue in this chat.",
                         "仅新建文件，保留已有文件。如需复核，请在本对话继续。"))
            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
    }

    private func load() async {
        guard current, !busy else { return }
        loading = true
        defer { loading = false }
        busy = true
        failed = false
        folder = nil
        prepared = nil
        do {
            let state = try await scope.request(in: workspace)
            guard current else { busy = false; return }
            folder = state
            if eligible, preview == nil { await prepare() }
        } catch { failed = true }
        busy = false
    }

    private func prepare() async {
        defer { busy = false }
        guard let folder, current, eligible else { return }
        do {
            let file = try await download()
            guard current, let original = context.block.artifact, file.access.purpose == .saveAs,
                  file.access.workspaceID == scope.workspaceID, file.access.areaID == scope.area,
                  file.access.chatID == scope.chat, file.access.messageID == context.message.id,
                  file.access.reference.id == original.id, file.format == .markdown,
                  preview == nil ? file.access.reference == original : file.access.reference.revision > original.revision
            else { throw CancellationError() }
            prepared = WeeklyProjectSave(folder: folder, report: file.descriptor)
        } catch { failed = true }
    }

    private func submit(_ request: WeeklyReportProjectRequest) async {
        defer { busy = false }
        guard current, prepared?.request(name: name, id: identifier) == request else { failed = true; return }
        do {
            let fresh = try await scope.request(in: workspace)
            guard current, fresh == prepared?.folder, prepared?.request(name: name, id: identifier) == request
            else { failed = true; return }
        } catch { failed = true; return }

        // Never retry a delivery automatically. A push can refresh this row
        // before the HTTP response arrives, but the task remains in the chat.
        do {
            let client = try workspace.authenticated()
            let result: ProjectEditResults = try await client.post(["chat", "reports", "project"], body: request)
            outcome = .verify(result, for: request)
        } catch ServerError.response(409, _) { outcome = .conflict }
        catch ServerError.response(let code, _) where [400, 401, 403, 404, 426].contains(code) { outcome = .blocked }
        catch { outcome = .unknown }
        await workspace.refreshHandoff(session: scope.session)
    }
}
