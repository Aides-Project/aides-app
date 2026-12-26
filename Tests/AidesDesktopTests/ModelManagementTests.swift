import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ModelManagementTests {
    #if DEBUG
    @Test func removalExplainsScopeAndImpactWithoutExposingIdentity() throws {
        let name = "model-notice-" + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let language = DesktopLocalization(preferences: store)
        let connection = CloudConnection(method: .openAIKey)
        DesktopLocalization.$shared.withValue(language) {
            for (choice, scope, impact) in [(AppLanguage.english, "all workspace devices", "another model"),
                                            (.simplifiedChinese, "工作区的所有设备", "重新选择模型")] {
                language.language = choice
                let text = CloudConnectionNotice.removal(connection)
                #expect(text.contains(scope))
                #expect(text.contains(impact))
                #expect(text.contains(connection.method.displayLabel))
                #expect(!text.contains(connection.id.uuidString))
            }
        }
    }
    #endif
}

#if DEBUG
extension ModelManagementTests {
    @Test func noticesIncludeTheModelVariantSizeAndActualHost() throws {
        let workspace = Workspace(preview: true)
        let local = try #require(ModelHost(workspace))
        #expect(ModelHost.label(workspace) == L10n.text("This Mac"))
        workspace.previewConnection(WorkspaceConnection(mode: .remote("https://studio.example.invalid")))
        let remote = try #require(ModelHost(workspace))
        #expect(local != remote)
        let host = ModelHost.label(workspace)
        #expect(host.contains("studio.example.invalid"))
        let item = LocalModelLibraryPreview.installation
        let download = ModelHost.reviewer(item.variant, on: host)
        let removal = ModelHost.removal(item, from: host)
        #expect(download.contains(host))
        #expect(download.contains(item.variant.repository))
        #expect(download.contains(modelBytes(item.variant.sizeBytes)))
        #expect(removal.contains(host))
        #expect(removal.contains(item.modelName))
        #expect(removal.contains(item.variant.name))
        workspace.isConnected = false
        #expect(ModelHost(workspace) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func downloadFailureRetryCancellationAndStaleAction() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelDownloadTransport.self]
        let transport = URLSession(configuration: config)
        let workspace = Workspace()
        let library = LocalModelLibrary()
        let device = UUID()
        workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .interactive }, permits: { _, _ in false }) }
        defer {
            workspace.files.stop()
            transport.invalidateAndCancel()
            ModelDownloadTransport.posts[device] = nil
        }
        try await ServerClient.$testSession.withValue(transport) {
            let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
            try workspace.activateTestPeer(SyncBootstrap(state: AppState(), cursor: cursor, progress: []), device: device)
            let target = try #require(ModelHost(workspace))
            let model = LocalModelLibraryPreview.variant
            let first = await library.download(model, on: workspace, target: target)
            #expect(!first && !library.isUpdating)
            #expect(library.actionError == "Fixture failure")
            let retry = await library.download(model, on: workspace, target: target)
            #expect(retry && library.actionError == nil)
            #expect(library.installations.first?.status == .downloading)
            await library.cancel(model.id, on: workspace, target: target)
            #expect(library.installations.first?.status == .cancelled)
            workspace.isConnected = false
            let stale = await library.download(model, on: workspace, target: target)
            #expect(!stale)
            #expect(ModelDownloadTransport.posts[device] == 3)
            #expect(library.installations.first?.status == .cancelled)
            library.reset()
            #expect(library.installations.isEmpty && library.isLoading && !library.isUpdating)
        }
    }
}

/// Intercepts the entire ephemeral session, including background workspace
/// polls. No external server, MLX installation or real credential is involved.
private final class ModelDownloadTransport: URLProtocol, @unchecked Sendable {
    @MainActor static var posts = [UUID: Int]()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    private struct Delivery: Sendable {
        let transport: ModelDownloadTransport
        @MainActor func run() { transport.deliver() }
    }

    override func startLoading() {
        let delivery = Delivery(transport: self)
        Task { @MainActor in delivery.run() }
    }

    @MainActor private func deliver() {
        guard let url = request.url, let host = url.host, host.hasSuffix(".example.invalid"),
              let id = UUID(uuidString: String(host.prefix(36))),
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic" else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidAddress)
            return
        }
        let variant = LocalModelLibraryPreview.variant
        let download = url.path == "/api/v1/local-models/download"
        let cancel = url.path == "/api/v1/local-models/" + variant.id + "/cancel"
        guard request.httpMethod == "POST", download || cancel else { return }
        Self.posts[id, default: 0] += 1
        let failed = Self.posts[id] == 1
        let item = LocalModelInstallation(variant: variant, modelName: "Sample", status: cancel ? .cancelled : .downloading,
                                          downloadedBytes: 128, error: nil)
        do {
            let data = try failed ? JSONEncoder().encode(["reason": "Fixture failure"]) : JSONEncoder().encode([item])
            guard let reply = HTTPURLResponse(url: url, statusCode: failed ? 422 : 200,
                                              httpVersion: nil, headerFields: nil) else { throw ServerError.invalidResponse }
            client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}
#endif
