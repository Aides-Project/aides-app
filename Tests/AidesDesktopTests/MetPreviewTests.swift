import AidesCore
import Foundation
import ImageIO
import Testing
@testable import AidesDesktop

@MainActor
struct MetPreviewTests {
    private let row = ComponentJSON.object([
        "objectID": .string("17"), "metadataDate": .string("2026-01-01T00:00:00Z"),
        "objectURL": .string("https://www.metmuseum.org/art/collection/search/17"),
        "title": .string("Study"), "citation": .string("The Met, CC0"), "openImage": .bool(true)
    ])

    private func result(_ item: ComponentJSON) -> ComponentJSON {
        .object(["source": .string("met"), "status": .string("ok"), "items": .array([item])])
    }

    private func response(ttl: Int = 60_000) throws -> ComponentJSON {
        let canvas = try #require(CGContext(data: nil, width: 13, height: 19, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red: 1, green: 0.4, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 13, height: 19))
        let bytes = NSMutableData()
        let target = try #require(CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(target, try #require(canvas.makeImage()), nil)
        try #require(CGImageDestinationFinalize(target))
        return .object(["status": .string("ok"), "objectID": .string("17"),
            "revision": .string(row.text("metadataDate")), "citation": .string(row.text("citation")),
            "milliseconds": .number(Double(ttl)), "mediaType": .string("image/png"),
            "width": .number(13), "height": .number(19), "digest": .string(ArtifactFormat.digest(bytes as Data)),
            "png": .string((bytes as Data).base64EncodedString())])
    }

    @Test func requiresSingleCurrentOpenDetail() {
        let ok = result(row)
        for bad in [ok.updating("source", .string("other")), ok.updating("status", .string("partial")),
                    ok.updating("items", .array([row, row])), result(row.updating("openImage", .bool(false))),
                    result(row.updating("openImage", .string("true"))), result(row.updating("metadataDate", nil)),
                    result(row.updating("objectID", .string("017"))), result(row.updating("objectURL", .string("file:///"))),
                    result(row.updating("citation", .string("")))] {
            #expect(MetPreviewDetail(bad) == nil)
        }
    }

    @Test func rejectsSubstitutionAndChargesTransitTime() async throws {
        let detail = try #require(MetPreviewDetail(result(row)))
        let ok = try response()
        let bad: [String: ComponentJSON] = [
            "status": .string("denied"), "objectID": .string("71"), "revision": .string("2026-01-02T00:00:00Z"),
            "citation": .string("another credit"), "mediaType": .string("image/jpeg"), "width": .number(14),
            "height": .number(19.5), "png": .string("@"), "digest": .string(String(repeating: "0", count: 64)),
            "url": .string("https://example.invalid"), "milliseconds": .number(60_001)
        ]
        for (key, value) in bad {
            let rejected = await detail.verify(ok.updating(key, value), scope: UUID(), started: .now)
            #expect(rejected == nil, "Must reject changed \(key)")
        }
        let malformed = Data("Not a PNG".utf8)
        let fake = ok.updating("digest", .string(ArtifactFormat.digest(malformed)))
            .updating("png", .string(malformed.base64EncodedString()))
        #expect(await detail.verify(fake, scope: UUID(), started: .now) == nil)
        #expect(await detail.verify(ok, scope: UUID(), started: .now - .seconds(60)) == nil)
        #expect(await detail.verify(try response(ttl: 0), scope: UUID(), started: .now) == nil)
    }

    @Test func decodedOnceInMemoryThenPurged() async throws {
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        let pipeline = ImagePipeline(store: ImageStore(directory: root))
        let detail = try #require(MetPreviewDetail(result(row)))
        let reply = try response()
        var count = 0
        let preview = MetPreview(detail: detail, pipeline: pipeline, active: { true }) {
            count += 1
            return reply
        }
        #expect(preview.phase == .ready && count == 0)
        await preview.load()
        let ref = try #require(preview.reference)
        #expect(ref.policy == .memoryOnly && ref.expiresAt != nil && ref.scope == preview.scope)
        #expect(preview.phase == .showing && preview.image?.width == 13 && preview.image?.height == 19)
        #expect(await preview.fetch(ref) == nil)
        await preview.load()
        preview.end()
        await preview.load()
        #expect(count == 1 && preview.phase == .ended && preview.reference == nil && preview.image == nil)
        #expect(pipeline.peek(ref, from: Probe()) == nil)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func hiddenOrRevokedWhileWaitingCannotResurrect() async throws {
        let detail = try #require(MetPreviewDetail(result(row)))
        let reply = try response()
        @MainActor final class Grant { var allowed = true }
        for revoked in [true, false] {
            let grant = Grant()
            var resume: CheckedContinuation<Void, Never>?
            let preview = MetPreview(detail: detail, active: { grant.allowed }) {
                await withCheckedContinuation { resume = $0 }
                return reply
            }
            let request = Task { await preview.load() }
            while resume == nil { await Task.yield() }
            if revoked { grant.allowed = false } else { preview.end() }
            resume?.resume()
            await request.value
            #expect(preview.phase == .ended && preview.image == nil)
        }
    }

    @Test func expiresWhileIdle() async throws {
        let detail = try #require(MetPreviewDetail(result(row)))
        let reply = try response(ttl: 250)
        let preview = MetPreview(detail: detail, active: { true }) { reply }
        await preview.load()
        let ref = try #require(preview.reference)
        try await Task.sleep(for: .milliseconds(350))
        #expect(preview.phase == .ended && preview.image == nil && preview.reference == nil)
        #expect(ImagePipeline.shared.peek(ref, from: Probe()) == nil)
    }

    private final class Probe: ImageSource {
        func allows(_ reference: ImageReference) -> Bool { true }
        nonisolated func decode(_ data: Data, for reference: ImageReference) -> CGImage? { nil }
    }
}

#if DEBUG
/// Block all traffic, including any background work from the synthetic
/// workspace lease. Only the ComponentClient's injected transport responds.
private final class MetBlockedSession: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

extension MetPreviewTests {
    @Test func approvedLeaseAndExactProjectPayload() async throws {
        let workspaceID = UUID(), area = UUID(), project = UUID(), device = UUID()
        let page = UUID(), connector = UUID(), approval = UUID(), installation = UUID()
        func id(_ key: UUID) -> ComponentJSON { .string(key.uuidString) }
        let action = ComponentJSON.object(["id": .string("object"), "operation": .string("object")])
        let operation = ComponentJSON.object([
            "id": .string("object"), "availability": .array([.string("view")]),
            "effects": .array([.string("read"), .string("outbound")]),
            "execution": .object(["adapter": .string("host"), "capability": .string("service"),
                                  "version": .number(1), "action": .string("read"),
                                  "profile": .object(["id": .string("met")])])
        ])
        let package = ComponentJSON.object([
            "id": id(installation), "generation": id(UUID()), "memberAreas": .array([id(area)]),
            "manifest": .object(["id": .string("art")]),
            "connectors": .object(["met": .object(["operations": .array([operation]),
                "purposeUses": .object(["object": .array([.string("display")])])])])
        ])
        let shared = ComponentJSON.object(["installation": id(installation), "enabled": .bool(true),
            "area": id(area), "projects": .array([id(project)]), "entry": .string("met"), "version": .number(9)])
        let binding = shared.updating("id", id(page)).updating("kind", .string("view"))
            .updating("connector", id(connector)).updating("connectorVersion", .number(9))
        let source = shared.updating("id", id(connector)).updating("kind", .string("connector"))
            .updating("operations", .array([.string("object")])).updating("dataPurposes", .array([.string("display")]))
        let catalog = ComponentJSON.object(["workspaceID": id(workspaceID), "revision": .number(1),
            "memberships": .bool(true), "areaEnabled": .bool(true), "installations": .array([package]),
            "bindings": .array([binding, source])])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MetBlockedSession.self]
        let session = URLSession(configuration: config)
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer { workspace.files.stop(); session.invalidateAndCancel() }
        try await ServerClient.$testSession.withValue(session) {
            let cursor = SyncCursor(workspaceID: workspaceID, generation: UUID(), position: 0)
            try workspace.activateTestPeer(.init(state: AppState(), cursor: cursor, progress: []), device: device)
            let reply = try response()
            var calls: [ComponentClient.Payload] = []
            let client = ComponentClient(area: area) { payload in
                if payload["action"] == .string("catalog") { return catalog }
                calls.append(payload)
                return reply
            }
            client.chatProject = project
            await client.refresh(force: true)
            @MainActor func make(_ token: ComponentJSON?, using selected: ComponentJSON) -> MetPreview? {
                MetPreview.approved(workspace: workspace, client: client, binding: selected, action: action,
                                    result: result(row), approval: token)
            }
            #expect(make(nil, using: binding) == nil)
            #expect(make(id(approval), using: binding.updating("version", .number(8))) == nil)
            client.chatProject = UUID()
            #expect(make(id(approval), using: binding) == nil)
            client.chatProject = project
            let preview = try #require(make(id(approval), using: binding))
            #expect(calls.isEmpty)
            await preview.load()
            #expect(calls == [["action": .string("metImage"), "workspaceID": id(workspaceID),
                "area": id(area), "binding": id(page), "version": .number(9),
                "project": id(project), "approval": id(approval), "objectID": .string("17")]])
            #expect(preview.image != nil)
            client.chatProject = nil
            #expect(!preview.active() && preview.image == nil)
            client.chatProject = project
            workspace.deviceID = UUID()
            #expect(!preview.active() && preview.image == nil)
            workspace.deviceID = device
            client.invalidate()
            #expect(!preview.active() && preview.image == nil)
            preview.end()
        }
    }
}
#endif
