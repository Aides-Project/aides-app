#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// No saved connection, file bookmark or native adapter. Every request on the
/// synthetic workspace's ephemeral session stays inside this URLProtocol.
private final class ProjectEditFolderTransport: URLProtocol, @unchecked Sendable {
    static let host = UUID(), area = UUID(), project = UUID(), legacy = UUID(), revision = UUID()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "127.0.0.1",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic",
              request.value(forHTTPHeaderField: ProjectEditProtocol.header) == ProjectEditProtocol.version else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidAddress)
            return
        }
        let id = UUID(uuidString: url.deletingLastPathComponent().lastPathComponent)
        let headers = id == Self.legacy ? [:] : [ProjectEditProtocol.header: ProjectEditProtocol.version]
        let payload: Data?
        if url.lastPathComponent == "edit-folder", let id, [Self.project, Self.legacy].contains(id) {
            let binding = ProjectEditBinding(revision: Self.revision, target: Self.host, folder: "Weekly",
                access: ProjectEditAccess(mode: .direct, recursive: true, exclusions: ["private"]))
            let revoke = request.httpMethod == "POST"
            payload = try? JSONEncoder().encode(ProjectEditFolderState(project: id, area: Self.area,
                binding: revoke ? nil : binding, available: !revoke))
        } else if url.lastPathComponent == "project-edit-devices" {
            payload = Data("[]".utf8)
        } else { return } // Keep long polls pending until the session is invalidated.
        guard let payload, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
        else { client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse); return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
struct ProjectEditFolderSessionTests {
    @Test(.timeLimit(.minutes(1)))
    func hostAndPeerManageOnlyTheActiveSession() async throws {
        typealias Peer = ProjectEditFolderTransport
        var initial = AppState()
        initial.areas = [Area(id: Peer.area, name: "Reading", icon: .book, sortOrder: 0)]
        initial.projects = [Project(name: "Reading log", areaID: Peer.area, id: Peer.project),
                            Project(name: "Legacy", areaID: Peer.area, id: Peer.legacy)]
        let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
        for local in [true, false] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [Peer.self]
            let session = URLSession(configuration: config)
            let workspace = Workspace()
            workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .interactive }, permits: { _, _ in false }) }
            defer {
                // Long polls and the bridge can schedule a final request during teardown.
                // Retire the lease before invalidating its URLSession.
                try? workspace.authenticated().requests?.invalidate()
                workspace.files.stop()
                session.invalidateAndCancel()
            }
            try await ServerClient.$testSession.withValue(session) {
                let transport = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:41967"),
                    credential: .init(token: "synthetic", deviceID: local ? Peer.host : UUID()))
                try workspace.activateLoopbackPeer(.init(state: initial, cursor: cursor, progress: []), using: transport, local: local)
                workspace.files.board.host = Peer.host
                workspace.files.board.profiles = [.init(Peer.host, alias: "Studio", enabled: false)]
                let context = try #require(ProjectEditFolderContext(workspace, project: Peer.project, area: Peer.area))
                let legacy = try #require(ProjectEditFolderContext(workspace, project: Peer.legacy, area: Peer.area))
                do {
                    _ = try await legacy.request(in: workspace)
                    Issue.record("No protocol acknowledgment")
                } catch ServerError.response(426, _) {}
                let state = try await context.request(in: workspace)
                #expect(state.binding?.access.mode == .direct)
                #expect(state.binding?.access.exclusions == ["private"])
                if let path = ProcessInfo.processInfo.environment["AIDES_EDIT_FOLDER_EVIDENCE"] {
                    try await capture(workspace, context: context, local: local, at: path)
                }
                let draft = ProjectEditFolderDraft(state.binding)
                let request = try #require(draft.change(in: state, host: nil, requester: context.requester, remove: true))
                let result = try await context.request(in: workspace, save: request)
                #expect(result.binding == nil && !result.available)
                workspace.isConnected = false
                #expect(!context.current(in: workspace))
                do {
                    _ = try await context.request(in: workspace, save: request)
                    Issue.record("Disconnected session reused")
                } catch is CancellationError {}
            }
        }
    }

    private func capture(_ workspace: Workspace, context: ProjectEditFolderContext,
                         local: Bool, at path: String) async throws {
        _ = NSApplication.shared
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let key = UserDefaults.argumentDomain
        let original = UserDefaults.standard.volatileDomain(forName: key)
        let language: AppLanguage = local ? .english : .simplifiedChinese
        UserDefaults.standard.setVolatileDomain(original.merging(["aides.language": language.rawValue]) { _, new in new },
                                                  forName: key)
        defer { UserDefaults.standard.setVolatileDomain(original, forName: key) }
        let root = ProjectEditFolderSheet(workspace: workspace, context: context)
            .frame(width: local ? 560 : 430, height: 680)
            .background(Color(nsColor: .windowBackgroundColor)).desktopColors()
            .environment(\.desktopTypography, DesktopTypography(ui: local ? 14 : 18))
            .environment(\.colorScheme, local ? .light : .dark)
        let view = NSHostingView(rootView: root)
        let panel = NSPanel(contentRect: .init(origin: .zero, size: view.fittingSize),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.appearance = NSAppearance(named: local ? .aqua : .darkAqua)
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0
        panel.contentView = view
        panel.orderBack(nil)
        defer { panel.close() }
        try await Task.sleep(for: .milliseconds(400))
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: folder.appending(path: local ? "host-560-en.png" : "paired-430-zh.png"))
    }
}
#endif
