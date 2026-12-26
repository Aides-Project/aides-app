import AidesCore
import Foundation
import Observation

/// Captured when the user chooses an action. A queued task must never pick
/// up another workspace's credentials, even if the model ID is identical.
struct ModelHost: Equatable {
    let session: ChatSession
    let host: UUID?
    let local: Bool

    @MainActor init?(_ workspace: Workspace) {
        guard let session = ChatSession(workspace) else { return nil }
        self.session = session
        host = workspace.files.board.host
        local = workspace.isLocalMode
    }

    @MainActor static func label(_ workspace: Workspace, language: AppLanguage = DesktopLocalization.shared.language) -> String {
        if workspace.isLocalMode { return L10n.lookup("This Mac", language: language) }
        if let id = workspace.files.board.host { return workspace.deviceLabel(id) }
        return [L10n.lookup("Workspace host", language: language), workspace.address].joined(separator: " · ")
    }

    static func removal(_ item: LocalModelInstallation, from host: String) -> String {
        L10n.text("Delete \(item.modelName) (\(item.variant.name)) from \(host)? Existing chats and task history are kept.")
    }

    static func reviewer(_ variant: LocalModelVariant, on host: String) -> String {
        L10n.text("Download \(variant.repository) (\(modelBytes(variant.sizeBytes))) on \(host)? Enabling it is a separate step.")
    }
}

@MainActor
@Observable
final class LocalModelLibrary {
    private(set) var installations: [LocalModelInstallation] = []
    private(set) var isLoading = true
    private(set) var isUpdating = false
    private(set) var refreshError: String?
    private(set) var actionError: String?
    @ObservationIgnored private var requestID = UUID()

    func reset() {
        requestID = UUID()
        installations = []
        isLoading = true
        isUpdating = false
        refreshError = nil
        actionError = nil
    }

    func watch(_ workspace: Workspace) async {
        guard let target = ModelHost(workspace) else { return }
        while !Task.isCancelled && target == ModelHost(workspace) {
            await refresh(workspace)
            let downloading = installations.contains { $0.status == .downloading }
            do {
                try await Task.sleep(for: .seconds(downloading ? 1.5 : 6))
            } catch {
                return
            }
        }
    }

    func refresh(_ workspace: Workspace) async {
        guard !isUpdating, let target = ModelHost(workspace), !Task.isCancelled else { return }
        let id = UUID()
        requestID = id
        do {
            let updated: [LocalModelInstallation]
            if workspace.isPreview {
                updated = [LocalModelLibraryPreview.installation]
            } else {
                updated = try await workspace.authenticated().get(["local-models"])
            }
            guard requestID == id, target == ModelHost(workspace), !Task.isCancelled else { return }
            installations = updated
            refreshError = nil
        } catch {
            guard requestID == id, target == ModelHost(workspace), !Task.isCancelled else { return }
            refreshError = error.localizedDescription
        }
        isLoading = false
    }

    func clearActionError() { actionError = nil }

    @discardableResult
    func download(_ variant: LocalModelVariant, on workspace: Workspace, target: ModelHost) async -> Bool {
        await apply(on: workspace, target: target) { client in
            try await client.post(["local-models", "download"], body: LocalModelDownloadRequest(variantID: variant.id))
        }
    }

    func cancel(_ id: String, on workspace: Workspace, target: ModelHost) async {
        await apply(on: workspace, target: target) { client in
            try await client.post(["local-models", id, "cancel"], body: EmptyModelOperation())
        }
    }

    func remove(_ id: String, from workspace: Workspace, target: ModelHost) async {
        await apply(on: workspace, target: target) { client in
            try await client.delete(["local-models", id])
        }
    }

    @discardableResult
    private func apply(
        on workspace: Workspace, target: ModelHost, _ operation: (ServerClient) async throws -> [LocalModelInstallation]
    ) async -> Bool {
        guard !Task.isCancelled, !isUpdating, target == ModelHost(workspace), !workspace.isPreview else { return false }
        let id = UUID()
        requestID = id
        actionError = nil
        isUpdating = true
        defer {
            if requestID == id {
                isUpdating = false
                isLoading = false
            }
        }
        do {
            let updated = try await operation(workspace.authenticated())
            guard requestID == id, target == ModelHost(workspace), !Task.isCancelled else { return false }
            installations = updated
            refreshError = nil
            return true
        } catch {
            guard requestID == id, target == ModelHost(workspace), !Task.isCancelled else { return false }
            actionError = error.localizedDescription
            return false
        }
    }
}

private struct EmptyModelOperation: Encodable, Sendable {}

enum LocalModelLibraryPreview {
    static let variant = LocalModelVariant(
        id: "example-mlx-4bit", name: "4-bit", repository: "preview/sample-mlx-4bit",
        sizeBytes: 825_000_000, acceptsImages: false, memoryBytes: 1_500_000_000, contextLength: 32_768
    )
    private static let vision = LocalModelVariant(
        id: "example-mlx-8bit", name: "8-bit", repository: "preview/sample-vision-mlx-8bit",
        sizeBytes: 1_280_000_000, acceptsImages: true, memoryBytes: 2_700_000_000, contextLength: 32_768
    )

    static let installation = LocalModelInstallation(
        variant: variant, modelName: "Sample Text", status: .downloaded,
        downloadedBytes: variant.sizeBytes, loaded: false, error: nil
    )

    static func page(query: String) -> LocalModelCatalogPage {
        let entries = [
            LocalModelCatalogEntry(id: "sample-text", name: "Sample Text", variants: [variant]),
            LocalModelCatalogEntry(id: "sample-vision", name: "Sample Vision", variants: [vision])
        ]
        let keyword = query.trimmed
        return LocalModelCatalogPage(
            models: keyword.isEmpty ? entries : entries.filter { $0.name.localizedCaseInsensitiveContains(keyword) },
            nextPage: nil
        )
    }
}
