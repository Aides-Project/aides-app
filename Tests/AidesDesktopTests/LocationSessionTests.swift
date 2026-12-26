import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct LocationSessionTests {
    typealias J = ComponentJSON

    @MainActor private final class Peer {
        let workspace = UUID(), device = UUID(), area = UUID(), link = UUID(), page = UUID(), account = UUID()
        var connected = true
        var target: UUID?
        var revision = "1"
        var approval = false
        var wrongPage = false
        var reviewCalls = [ComponentClient.Payload]()
        var requests = [FileLocationRequest]()
        var continuation: CheckedContinuation<FileLocationReply,Never>?
        var delay: FileLocationAction?
        var status = FileLocationStatus.available
        let file = FileLocationItem(id:"summary",name:"Report.txt",kind:"file",version:"2",size:3,
                                    actions:[.preview,.details,.download])
        var root: FileLocation {
            .init(reference:.init(workspace:workspace,area:area,page:page,binding:link,revision:revision),
                  provider:target == nil ? .onedrive : .apple,name:"Work",device:target,root:"Reports",status:status,
                  actions:status == .available ? [.browse,.preview,.details,.download] : [])
        }
        var payload: J { .object(["type":.string("text"),"text":.string("ABC")]) }

        lazy var client: ComponentClient = .init(area:area) { [unowned self] fields in
            func id(_ uuid: UUID) -> J { .string(uuid.uuidString) }
            if fields["action"] == .string("catalog") {
                let connector: J = .object(["id":id(link),"area":id(area),"kind":.string("connector"),
                    "enabled":.bool(true),"installation":id(account),"version":.number(1)])
                let view: J = .object(["id":id(page),"area":id(area),"kind":.string("view"),"connector":id(link),
                    "enabled":.bool(true),"installation":id(account),"connectorVersion":.number(1),"version":.number(2)])
                return .object(["workspaceID":id(workspace),"revision":.number(1),
                                "installations":.array([]),"bindings":.array([connector,view])])
            }
            reviewCalls.append(fields)
            guard fields["action"] == .string("approve"), fields["binding"] == id(page),
                  fields["workspaceID"] == id(workspace), fields["area"] == id(area) else {
                throw ServerError.invalidResponse
            }
            if fields["inspect"] == .bool(true) {
                let review: J = .object(["operation":.string("preview"),"effects":.array([.string("outbound")]),
                                          "target":.string("Service"),"arguments":.string("{}")])
                return .object(["status":.string("waiting"),"originDevice":id(device),"review":review,
                                "summary":.string("preview\noutbound\nService\n\n\n{}"),
                                "reviewDigest":.string(String(repeating:"a",count:64))])
            }
            if fields["allow"] == .bool(false) { return .object(["status":.string("denied")]) }
            return .object(["status":.string("ok"),"data":.object(["name":.string(file.name),
                "size":.number(3),"kind":.string("staged"),"preview":payload])])
        }

        func session() async -> FileLocationSession {
            await client.refresh()
            let scope = LocationScope(workspace:workspace,area:area,project:nil)
            let session = FileLocationSession(scope:scope,client:client,device:device,connected:{ self.connected }) { [self] call, waitingForApple in
                #expect(waitingForApple == (target != nil && (call.action == .browse || call.action == .details)))
                requests.append(call)
                guard let action = call.action else { return .init(status:.available,locations:[root]) }
                if delay == action { return await withCheckedContinuation { continuation = $0 } }
                if action == .browse { return .init(status:.available,items:[file]) }
                if approval {
                    return .init(status:.waiting,approval:call.requestID,approvalPage:wrongPage ? UUID() : page,summary:"Report.txt")
                }
                return .init(status:.available,preview:payload)
            }
            session.reload()
            await session.task?.value
            #expect(requests.count == 1 && requests.first?.action == nil)
            session.open(root)
            await session.task?.value
            session.select(file)
            return session
        }
    }

    @Test(arguments:["renew","pause","disconnect","epoch"])
    func clearOnAccessChange(_ change: String) async {
        let peer = Peer()
        let session = await peer.session()
        #expect(session.sourceView == peer.page.uuidString)
        session.perform(.preview)
        await session.task?.value
        #expect(session.preview?.name == peer.file.name)
        #expect(session.canReadPreview)
        switch change {
        case "renew": peer.revision = "2"
        case "pause": peer.status = .paused
        case "disconnect": peer.connected = false
        default: peer.client.invalidate()
        }
        if change == "disconnect" || change == "epoch" { #expect(!session.canReadPreview) }
        await session.revalidate()
        #expect(!session.canReadPreview)
        #expect(session.preview == nil && session.content == nil && session.selected == nil)
        #expect(session.directory == nil && session.pending == nil)
        #expect(session.sourceView == nil)
        #expect(peer.requests.filter { $0.action == .browse }.count == 1)
    }

    @Test(arguments:[FileLocationAction.download,.preview])
    func cancelIgnoresLateCompletion(_ action: FileLocationAction) async throws {
        let peer = Peer()
        peer.delay = action
        let session = await peer.session()
        session.perform(action)
        for _ in 0..<100 where peer.continuation == nil { await Task.yield() }
        let late = try #require(peer.continuation)
        #expect(session.busy && session.action == action)
        let task = session.task
        session.cancel()
        late.resume(returning:.init(status:.available,preview:peer.payload))
        await task?.value
        #expect(session.directory == nil && session.preview == nil && !session.busy)
        #expect(peer.requests.filter { $0.action == action }.count == 1)
    }

    @Test(arguments:["retarget", "revoke", "offline", "expired", "locked"])
    func clearPendingDownloadWithoutOpeningTheOtherMac(_ change: String) async throws {
        let peer = Peer()
        peer.target = UUID()
        peer.delay = .download
        let session = await peer.session()
        let original = peer.root
        session.perform(.download)
        for _ in 0..<100 where peer.continuation == nil { await Task.yield() }
        let late = try #require(peer.continuation)
        let task = session.task
        switch change {
        case "retarget": peer.target = UUID()
        case "revoke": peer.status = .denied
        case "offline": peer.status = .offline
        case "locked": peer.status = .locked
        default: peer.status = .expired
        }
        await session.revalidate()
        late.resume(returning:.init(status:.available))
        await task?.value
        #expect(original.root == peer.root.root)
        #expect(session.locations == [peer.root])
        #expect(session.directory == nil && session.selected == nil && session.deadline == nil)
        #expect(session.pending == nil && session.preview == nil && session.task == nil && !session.busy)
        session.open(original)
        #expect(peer.requests.compactMap(\.action) == [.browse,.download])
    }

    @Test(arguments:["anotherMac","allow","deny","changed","unrelated"])
    func approvalDoesNotReplay(_ path: String) async throws {
        let peer = Peer()
        let session = await peer.session()
        peer.approval = true
        peer.wrongPage = path == "unrelated"
        session.perform(.preview)
        await session.task?.value
        let op = try #require(peer.requests.last)
        if peer.wrongPage {
            #expect(peer.reviewCalls.isEmpty && session.pending == nil && session.preview == nil)
            return
        }
        let review = try #require(session.pending)
        #expect(review.id == op.requestID)
        #expect(peer.reviewCalls.count == 1 && peer.reviewCalls.first?["inspect"] == .bool(true))
        switch path {
        case "anotherMac": await session.pickup(review)
        case "changed":
            peer.client.invalidate()
            session.decide(review,allow:true)
        default: session.decide(review,allow:path == "allow")
        }
        await session.task?.value
        session.decide(review,allow:true)
        await session.task?.value
        #expect((session.preview != nil) == ["allow","anotherMac"].contains(path))
        #expect(peer.requests.filter { $0.action == .preview }.count == 1)
        #expect(peer.reviewCalls.count == (path == "changed" ? 1 : 2))
        if path == "anotherMac" { #expect(peer.reviewCalls.last?["allow"] == nil) }
        #expect(session.pending == nil)
    }
}
