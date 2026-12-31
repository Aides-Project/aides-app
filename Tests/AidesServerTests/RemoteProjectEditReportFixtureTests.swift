#if DEBUG
import AidesCore
@testable import AidesExecution
import Darwin
import Foundation
import Testing
@testable import AidesServer

/// Invoked by scripts/remote_report.py only while its disposable TLS host is
/// stopped. The registered devices, folder grant and CSV import must already
/// exist. Never seed the ledger, mint a grant or synthesize an artifact.
struct RemoteProjectEditReportFixtureTests {
    private struct Scope: Decodable {
        let workspace, device, area, project, chat, target, revision, document: UUID
    }

    private struct Issued: Encodable {
        let access: ArtifactAccess
        let data: Data
        let digest: String
    }

    private func check(_ path: String, directory: Bool = true) throws {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_uid == geteuid(),
              (info.st_mode & S_IFMT) == S_IFDIR ||
              (!directory && (info.st_mode & S_IFMT) == S_IFREG && info.st_nlink == 1)
        else { throw StorageError("Invalid fixture entry.") }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_REMOTE_REPORT_ROOT"] != nil))
    func issueRemoteProjectReport() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = try #require(env["AIDES_REMOTE_REPORT_ROOT"])
        try #require(root.wholeMatch(of: #/\/private\/tmp\/aides-reading-[a-z0-9_]+/#) != nil)
        try check(root)
        var info = stat()
        guard lstat(root, &info) == 0, info.st_mode & 0o077 == 0 else { throw StorageError("Private fixture required.") }
        let scratch = URL(filePath: root + "/report-fixture", directoryHint: .isDirectory)
        try check(scratch.path)
        for item in ["cache", "fixture-models", "issued.json"] {
            guard lstat(scratch.appending(path: item).path, &info) != 0, errno == ENOENT else {
                throw StorageError("Expected a new fixture.")
            }
        }
        let scope = try JSONDecoder().decode(Scope.self, from: Data(try #require(env["AIDES_REMOTE_REPORT_SCOPE"]).utf8))
        let support = root + "/Application Support"
        let path = support + "/Aides"
        try check(support)
        try check(path)
        let entries = try #require(FileManager.default.enumerator(atPath: path))
        while let name = entries.nextObject() as? String {
            try check(path + "/" + name, directory: false)
        }
        let host = try Host(environment: ["AIDES_DATA_DIR": path, "AIDES_MODEL_CACHE_DIR": scratch.appending(path: "cache").path])
        // Foundation can shorten /private/tmp to /tmp. Compare the actual
        // no-follow descriptor to the strictly checked physical directory.
        let lock = try ChatAttachmentFiles.withDirectory(in: host.directory) { folder in
            var expected = stat(), actual = stat()
            guard lstat(path, &expected) == 0, fstat(folder, &actual) == 0,
                  expected.st_dev == actual.st_dev, expected.st_ino == actual.st_ino else {
                throw StorageError("Fixture directory changed.")
            }
            return try Host.acquireProcessLock(in: folder)
        }
        defer { close(lock) }
        let initial = try #require(try StateStore<ServerState>.readExisting(directory: host.directory))
        try #require(initial.workspaceID == scope.workspace && initial.devices?.host == scope.device)
        try #require(initial.app.devices.count == 3 && initial.app.devices.allSatisfy { $0.name == "Same Mac" })
        try #require(initial.runs.isEmpty && initial.documents?.count == 1)
        try #require(initial.accounts.identities.isEmpty && initial.accounts.links.isEmpty)
        try #require(initial.app.models.allSatisfy { !$0.hasCredential })
        let grant = try #require(initial.editFolders?[scope.project])
        try #require(grant.area == scope.area && grant.binding.target == scope.target)
        try #require(grant.binding.revision == scope.revision && grant.remoteSelection != nil)
        try grant.validate(in: initial, workspace: host.directory, online: false)
        let chat = try #require(initial.app.chats.first { $0.id == scope.chat })
        try #require(chat.projectID == scope.project && chat.title == "Synthetic" && chat.messages.isEmpty)
        let doc = try #require(initial.documents?.first)
        try #require(doc.id == scope.document && doc.name == "week.csv")
        try #require(doc.digest == "68a1b2aef53a43d9c335f0c3fe82112da0963b0b6411aa5c96ee198f72fe92d3")
        let service = try await AidesService(host: host)
        let library = try await ReviewTestLibrary(root: scratch, store: service.store)
        let registry = ComponentRegistry(workspace: host.directory)
        let state = await service.store.snapshot()
        let model = try #require(state.app.models.first { $0.kind == .mlx && $0.canRun })
        let options = try OperationGateway(registry: registry).options(OptionsRequest(chat), device: scope.device, in: state)
        var choice = TurnSelection(revision: options.scope.revision)
        choice.modelID = model.id
        choice.approved = [doc.id]
        choice.documents = [doc.id]
        choice.selectedOnly = true
        let route = try #require(ChatModelRoute(model, in: state.app))
        let input = NewMessage(text: "Prepare a weekly reading report from the selected seven-day record.",
            modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil,
            attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice, componentLocale: "en",
            expectedRoute: route, requestID: UUID())
        _ = try await ChatProjection.$enabled.withValue(true) {
            try await service.message(in: chat.id, input: input, deviceID: scope.device)
        }
        let claim = try #require(try await service.store.claimQueuedReply())
        try #require(claim.chatID == chat.id)
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, _ in
                try #require(request.provider == .mlx && request.apiKey == nil)
                let header = try #require(request.presentationFallbackHeader)
                let sources = request.context.blocks.filter { $0.kind == .reference }
                try #require(sources.count == 1)
                let key = try #require(sources.first?.citation)
                let text = header + "\n" + #"{"summary":"Synthetic report","blocks":[{"kind":"weeklyReport","source":"\#(key)","fallback":"Report"}]}"#
                return ModelOutput(text: text, inputTokens: 10, outputTokens: 4)
            })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: library.library, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(), registry: registry)
        let status = await runtime.run()
        let final = await service.store.snapshot()
        try #require(status == .completed)
        try #require(final.context.traces[claim.run.id]?.calls == 1)
        let reply = try #require(final.app.chats.first { $0.id == chat.id }?.messages.first { $0.id == claim.run.id })
        let ref = try #require(reply.presentation?.blocks.first { $0.id == "weekly-report" }?.artifact)
        let access = ArtifactAccess(workspaceID: scope.workspace, areaID: scope.area, chatID: chat.id,
                                    messageID: reply.id, reference: ref, purpose: .saveAs)
        let report = try await service.authorizedArtifact(access, deviceID: scope.device)
        let bytes = try JSONEncoder().encode(Issued(access: report.access, data: report.data, digest: report.sha256))
        try bytes.write(to: scratch.appending(path: "issued.json"), options: .withoutOverwriting)
    }
}
#endif
