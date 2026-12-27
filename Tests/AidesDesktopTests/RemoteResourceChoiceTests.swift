import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct RemoteResourceChoiceTests {
    let remote = UUID(), requester = UUID(), selection = UUID()

    @Test func onlyExactFolderRequestsCanTravelToAPeer() throws {
        let scope = ResourceScope(target: remote, project: UUID(), area: UUID(), previous: UUID(),
                                  access: .init(mode: .direct, recursive: true, exclusions: ["private"]))
        let pending = scope.fields.updating("id", .string(selection.uuidString))
            .updating("requester", .string(requester.uuidString)).updating("status", .string("pending"))
        let prompt = try #require(ResourcePrompt(pending, host: remote))
        let selected = try prompt.remoteChoice(name: "Weekly")
        #expect(selected == .object(["op": .string("selectRemote"), "id": .string(selection.uuidString),
                                     "name": .string("Weekly")]))
        #expect(throws: ServerError.self) { try prompt.remoteChoice(name: "/private/example") }
        #expect(throws: ServerError.self) { try prompt.remoteChoice(name: "../Weekly") }
        func accepts(_ request: ComponentJSON, from device: UUID) -> Bool {
            ResourceScope.acceptsPeerRequest(request, device: device, target: remote)
        }
        #expect(accepts(scope.request("start"), from: requester))
        #expect(accepts(scope.request("available"), from: requester))
        #expect(!accepts(scope.request("start", reuse: UUID()), from: requester))
        #expect(!accepts(scope.request("start").updating("target", .string(requester.uuidString)), from: requester))
        #expect(!accepts(scope.request("start").updating("purpose", .string("project")), from: requester))
        #expect(accepts(selected, from: remote))
        #expect(!accepts(selected, from: requester))
        #expect(!accepts(selected.updating("op", .string("select")), from: remote))
        for key in ["pin", "ticket", "path", "bookmark", "root", "reuse", "actions", "folder"] {
            #expect(!accepts(selected.updating(key, .string("secret")), from: remote))
            #expect(ResourcePrompt(pending.updating(key, .string("secret")), host: remote) == nil)
        }
        let reject = ComponentJSON.object(["op": .string("reject"), "id": .string(selection.uuidString)])
        #expect(accepts(reject, from: remote))
        #expect(!accepts(reject, from: requester))
        #expect(accepts(reject.updating("op", .string("cancel")), from: requester))
        #expect(accepts(reject.updating("op", .string("status")), from: requester))
        #expect(!accepts(.object(["op": .string("list")]), from: requester))
    }
}

#if DEBUG
/// Simulated authenticated responses only. No Keychain or adapters are used.
private final class RemoteFolderTransport: URLProtocol, @unchecked Sendable {
    static let host = PairedDevice(name: "Studio"), peer = PairedDevice(name: "Book")
    static let third = PairedDevice(name: "Book"), unpaired = UUID()
    static let area = UUID(), project = UUID(), selection = UUID()
    static let access = ProjectEditAccess(mode: .ask, recursive: true, exclusions: ["private"])
    static var scope: ResourceScope {
        ResourceScope(target: peer.id, project: project, area: area, previous: nil, access: access)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let hostname = url.host,
              let requester = [Self.host.id, Self.third.id].first(where: {
                  hostname.lowercased() == $0.uuidString.lowercased() + ".example.invalid"
              }),
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic",
              request.value(forHTTPHeaderField: ProjectEditProtocol.header) == ProjectEditProtocol.version else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidAddress)
            return
        }
        let payload: Data?
        switch (request.httpMethod, url.lastPathComponent) {
        case ("GET", "project-edit-devices"):
            payload = try? JSONEncoder().encode([Self.peer.id, Self.third.id, Self.unpaired])
        case ("POST", "resource-choices"):
            let row = Self.scope.fields.updating("requester", .string(requester.uuidString))
                .updating("id", .string(Self.selection.uuidString))
                .updating("name", .string("Reports")).updating("status", .string("ready"))
            payload = try? JSONEncoder().encode(row)
        case ("POST", "edit-folder"):
            let binding = ProjectEditBinding(revision: UUID(), target: Self.peer.id, folder: "Reports", access: Self.access)
            payload = try? JSONEncoder().encode(ProjectEditFolderState(
                project: Self.project, area: Self.area, binding: binding, available: true))
        default: return
        }
        guard let payload, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: [ProjectEditProtocol.header: ProjectEditProtocol.version])
        else { client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse); return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension RemoteResourceChoiceTests {
    @Test(.timeLimit(.minutes(1))) @MainActor
    func pairedRequesterReviewsTheExactDeviceAndTicket() async throws {
        typealias Peer = RemoteFolderTransport
        var initial = AppState()
        initial.areas = [Area(id: Peer.area, name: "Reading", icon: .book, sortOrder: 0)]
        initial.projects = [Project(name: "Notes", areaID: Peer.area, id: Peer.project)]
        initial.devices = [Peer.host, Peer.peer, Peer.third]
        let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Peer.self]
        let session = URLSession(configuration: config)
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .interactive }, permits: { _, _ in false }) }
        defer { workspace.files.stop(); session.invalidateAndCancel() }
        try await ServerClient.$testSession.withValue(session) {
            try workspace.activateTestPeer(.init(state: initial, cursor: cursor, progress: []), device: Peer.third.id)
            workspace.files.board.host = Peer.host.id
            let context = try #require(ProjectEditFolderContext(workspace, project: Peer.project, area: Peer.area))
            let peers = try await context.remoteDevices(in: workspace)
            #expect(peers == Set([Peer.peer.id, Peer.third.id]))
            #expect(workspace.deviceLabel(Peer.peer.id) != workspace.deviceLabel(Peer.third.id))
            let reply = try await workspace.resourceChoice(.object(["op": .string("status"),
                "id": .string(Peer.selection.uuidString)]), session: context.session, target: Peer.peer.id)
            let ready = try ReadyResource(reply, scope: Peer.scope, requester: context.requester, expected: Peer.selection)
            var draft = ProjectEditFolderDraft()
            draft.mode = .ask
            draft.recursive = true
            draft.exclusions = "private"
            draft.target = Peer.peer.id
            #expect(draft.choose(ready, host: Peer.host.id, project: Peer.project, area: Peer.area,
                                 requester: context.requester, remoteDevices: peers) == true)
            let baseline = ProjectEditFolderState(project: Peer.project, area: Peer.area, binding: nil, available: false)
            let change = try #require(draft.change(in: baseline, host: Peer.host.id,
                                                   requester: context.requester, remoteDevices: peers))
            let saved = try await context.request(in: workspace, save: change)
            #expect(saved.binding?.target == Peer.peer.id && saved.binding?.folder == ready.name)
            #expect(saved.binding?.access == Peer.access && change.ticket == Peer.selection)
            workspace.files.board.host = Peer.peer.id
            do {
                _ = try await context.remoteDevices(in: workspace)
                Issue.record("A peer must not also be the workspace host")
            } catch ServerError.invalidResponse {}
        }
    }
}
#endif
