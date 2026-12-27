import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension LocalImport {
    /// Send only the approved immutable bytes, never the source path hash.
    var copyPayload: ComponentJSON {
        .array(files.sorted(by: { $0.key < $1.key }).map { name, bytes in
            .object(["name": .string(name), "digest": .string(Self.digest(bytes)),
                     "content": .string(bytes.base64EncodedString())])
        })
    }

    static func checkDocumentSource(_ url: URL, protected: [String]) throws {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
        guard url.isFileURL, path != "/", !protected.contains(where: { raw in
            let root = URL(fileURLWithPath: raw).standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
            return path == root || path.hasPrefix(root + "/")
        }) else { throw StorageError("Choose a file outside protected folders.") }
    }

    static func documentSelection(at url: URL, protected: [String]) throws -> LocalImport {
        try checkDocumentSource(url, protected: protected)
        let metadata = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard metadata.isSymbolicLink != true else { throw StorageError("Choose a regular file or a specific folder outside protected locations.") }
        if metadata.isDirectory == true { return try LocalImport(at: url, documents: true) }
        guard formats.contains(url.pathExtension.lowercased()) else { throw StorageError("Unsupported file.") }
        let bytes = try read(url, limit: 2_097_152)
        return LocalImport(source: digest(bytes), files: [url.lastPathComponent: bytes])
    }
}

/// Captured before opening the picker, so a reconnect or a concurrent edit
/// cannot redirect an already approved batch to a different destination.
@MainActor
struct DocumentImportTarget {
    let epoch: UUID
    let revision: Int
    let destination: UUID
    let fields: ComponentClient.Payload

    init(client: ComponentClient, target: ComponentJSON, library: Bool, revision: Int) throws {
        guard let area = client.area, client.project == nil, client.revision == revision,
              let destination = UUID(uuidString: target.fieldID), target.text("area") == area.uuidString,
              let workspace = client.catalog?["workspaceID"], UUID(uuidString: workspace.stringValue ?? "") != nil
        else { throw ServerError.invalidResponse }
        var fields: ComponentClient.Payload = ["workspaceID": workspace, "area": .string(area.uuidString)]
        if library {
            guard client.bindings.contains(target), target.flag("enabled"), target["slots"] == nil,
                  let package = client.installations.first(where: { $0.fieldID == target.text("installation") })
            else { throw ServerError.invalidResponse }
            fields["installation"] = target["installation"]
            fields["entry"] = target["entry"]
            fields["generation"] = package["generation"] ?? .null
            fields["binding"] = target["id"]
            fields["version"] = target["version"]
        } else {
            guard client.datasets.contains(target), target.flag("documents"), !target.flag("quarantined")
            else { throw ServerError.invalidResponse }
            fields["dataset"] = target["id"]
            fields["version"] = target["revision"]
        }
        self.fields = fields
        self.epoch = client.epoch
        self.revision = revision
        self.destination = destination
    }

    func send(_ batch: LocalImport, client: ComponentClient) async throws {
        guard client.catalog?["copyImportVersion"]?.intValue == 1 else {
            throw StorageError("Update the App Server to import copies from this Mac.")
        }
        let files = await Task.detached { batch.copyPayload }.value
        guard epoch == client.epoch, fields["workspaceID"] == client.catalog?["workspaceID"] else {
            throw CancellationError()
        }
        var payload = fields
        payload["files"] = files
        let result: ComponentJSON
        do {
            result = try await client.change("importDocuments", payload, at: revision)
        } catch ServerError.response(409, _) {
            throw StorageError("Reload before saving.")
        } catch ServerError.response(403, _) {
            throw StorageError("This collection or library is no longer available for import.")
        } catch ServerError.response(413, _) {
            throw StorageError("Select a smaller folder.")
        }
        guard result["imported"]?.intValue == batch.files.count,
              result["workspaceID"] == fields["workspaceID"] else { throw ServerError.invalidResponse }
    }
}

extension Workspace {
    var importDeviceSummary: String {
        let source = deviceID.map { deviceLabel($0) } ?? L10n.text("This Mac")
        let destination = files.board.host.map { deviceLabel($0) } ?? L10n.text("Workspace host")
        return source + " → " + destination
    }

    func editDocuments(_ action: ComponentChange, client: ComponentClient, revision: Int) async throws {
        guard revision == client.revision, isConnected, connectionError == nil, !hasPendingTransition,
              let currentWorkspaceID, client.catalog?.text("workspaceID") == currentWorkspaceID.uuidString
        else { throw ServerError.invalidResponse }
        let _: ComponentCatalog = try await authenticated().post(["context","components"], body: ComponentEdit(revision, action))
        await client.refresh(force: true)
    }

    func chooseDocumentCopies(client: ComponentClient, target: ComponentJSON, library: Bool, revision: Int,
                              existing: [ComponentJSON], confirmation: Binding<ComponentConfirmation?>,
                              error: Binding<String?>, busy: Binding<Bool>? = nil,
                              window: NSWindow? = NSApp?.keyWindow) {
        guard let window, window.attachedSheet == nil, busy?.wrappedValue != true, !client.busy,
              let session = ChatSession(self) else { return }
        let remoteImport = client.catalog?["copyImportVersion"]?.intValue == 1
        guard remoteImport || isLocalMode else {
            error.wrappedValue = L10n.text("Update the App Server to import copies from this Mac.")
            return
        }
        guard let pin = try? DocumentImportTarget(client: client, target: target, library: library, revision: revision),
              let sender = deviceID, let workspace = currentWorkspaceID, pin.fields["workspaceID"] == .string(workspace.uuidString)
        else { error.wrappedValue = L10n.text("Reload before saving."); return }
        let generation = workspaceResetRevision
        let protected = files.protected
        let host = files.board.host
        let devices = importDeviceSummary
        let area = state.areas.first { $0.id == client.area }?.name ?? ""
        func current() -> Bool {
            window.isVisible && ChatSession(self) == session && sender == deviceID &&
            workspaceResetRevision == generation && currentWorkspaceID == workspace && pin.epoch == client.epoch &&
            revision == client.revision && files.board.host == host
        }
        let panel = AreaImportPanelFactory.importPanel(library: library)
        busy?.wrappedValue = true
        Task {
            defer { busy?.wrappedValue = false }
            guard current(), window.attachedSheet == nil,
                  await panel.beginSheetModal(for: window) == .OK, let url = panel.url, current() else { return }
            do {
                let batch = try await Task.detached { try LocalImport.documentSelection(at: url, protected: protected) }.value
                guard current() else { return }
                let lines = [devices,
                             AreaDataReview.field(L10n.text("Workspace"), String(workspace.uuidString.prefix(8))),
                             AreaDataReview.field(L10n.text("Area"), area),
                             AreaDataReview.field(library ? ccText("Library", "资料库") : L10n.text("Dataset"), target.fieldName),
                             AreaDataReview.field(ccText("Target ID", "目标 ID"), String(target.fieldID.prefix(8))),
                             L10n.text("Copies stay in this workspace. No ongoing access to the originals is granted."),
                             batch.summary, batch.copyImpact(existing: existing)]
                confirmation.wrappedValue = ComponentConfirmation(
                    title: library ? L10n.text("Import selected folder?") : L10n.text("Import copies?"),
                    summary: lines.joined(separator: "\n"), button: L10n.text("Import")) {
                    guard current() else { throw ServerError.response(status: 409, message: "Reload before saving.") }
                    if remoteImport {
                        try await pin.send(batch, client: client)
                    } else {
                        // Compatibility only for an older loopback host on this Mac.
                        let token = UUID(), directory = try await self.componentHandoff()
                        guard current() else { throw CancellationError() }
                        try await Task.detached { try batch.stage(in: directory, id: token) }.value
                        defer {
                            try? FileManager.default.removeItem(at: directory.appending(path: "Context/" + token.uuidString + ".json"))
                        }
                        guard current() else { throw CancellationError() }
                        let change: ComponentChange = library ? .importFiles(pin.destination, token) : .importCopies(pin.destination, token)
                        try await self.editDocuments(change, client: client, revision: revision)
                    }
                }
            } catch let failure {
                if current() { error.wrappedValue = L10n.error(failure.localizedDescription) }
            }
        }
    }
}

@MainActor
enum AreaImportPanelFactory {
    static func importPanel(library: Bool) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = library ? L10n.text("Import selected folder?") : L10n.text("Import copies…")
        panel.message = L10n.text("Copies stay in this workspace. No ongoing access to the originals is granted.")
        panel.canChooseDirectories = true
        panel.canChooseFiles = !library
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        if !library {
            panel.allowedContentTypes = [.folder] + LocalImport.formats.compactMap { UTType(filenameExtension: $0) }
        }
        return panel
    }
}
