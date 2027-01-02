import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct LocationSessionTests {
    typealias J = ComponentJSON

    @MainActor final class Peer {
        let workspace = UUID(), device = UUID(), area = UUID(), link = UUID(), page = UUID(), account = UUID()
        var connected = true
        var target: UUID?
        var revision = "1"
        var approval = false
        var wrongPage = false
        var digest = String(repeating:"a",count:64)
        var decided: String?
        var inspectionOffline = false
        var loseDecisionReply = false
        var pickupStatus: String?
        var delayPickup = false
        var releasePickup: CheckedContinuation<Void,Never>?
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
            if fields["action"] == .string("pageStatus"), let decided {
                return .object(["status":.string(decided)])
            }
            guard fields["action"] == .string("approve"), fields["binding"] == id(page),
                  fields["workspaceID"] == id(workspace), fields["area"] == id(area) else {
                throw ServerError.invalidResponse
            }
            if fields["inspect"] == .bool(true) {
                if inspectionOffline { throw URLError(.networkConnectionLost) }
                if decided != nil { throw ServerError.response(status:409,message:"") }
                let review: J = .object(["operation":.string("preview"),"effects":.array([.string("outbound")]),
                                          "target":.string("Service"),"arguments":.string("{}")])
                return .object(["status":.string("waiting"),"originDevice":id(device),"review":review,
                                "summary":.string("preview\noutbound\nService\n\n\n{}"),
                                "reviewDigest":.string(digest)])
            }
            if fields["pickup"] == .bool(true) {
                if delayPickup { await withCheckedContinuation { releasePickup = $0 } }
                if let pickupStatus { return .object(["status":.string(pickupStatus)]) }
            }
            if fields["allow"] == .bool(false) { return .object(["status":.string("denied")]) }
            if fields["allow"] == .bool(true), loseDecisionReply { throw URLError(.networkConnectionLost) }
            return .object(["status":.string("ok"),"data":.object(["name":.string(file.name),
                "size":.number(3),"kind":.string("staged"),"preview":payload])])
        }

        func browser() -> FileLocationSession {
            let scope = LocationScope(workspace:workspace,area:area,project:nil)
            return FileLocationSession(scope:scope,client:client,device:device,connected:{ self.connected }) { [self] call, waitingForApple in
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
        }

        func session() async -> FileLocationSession {
            await client.refresh()
            let session = browser()
            session.reload()
            await session.task?.value
            #expect(requests.count == 1 && requests.first?.action == nil)
            session.open(root)
            await session.task?.value
            session.select(file)
            return session
        }
    }

    @Test(arguments:[true,false])
    func closeReinspectAndDecideOnce(_ allow: Bool) async throws {
        let peer = Peer()
        let session = await peer.session()
        peer.approval = true
        session.perform(.preview)
        await session.task?.value
        let first = try #require(session.presentedReview)
        session.decide(first,allow:nil)
        session.decide(first,allow:true)
        session.perform(.preview)
        #expect(session.presentedReview == nil && session.canReopen && session.locked)
        #expect(session.notice == L10n.text("This request is still pending."))
        #expect(peer.reviewCalls.count == 1)
        session.reopen()
        session.reopen()
        await session.task?.value
        let confirmed = try #require(session.presentedReview)
        #expect(confirmed.id == first.id && confirmed.presentation != first.presentation)
        #expect(peer.reviewCalls.count == 2 && peer.reviewCalls.allSatisfy { $0["inspect"] == .bool(true) })
        session.decide(first,allow:!allow)
        session.decide(confirmed,allow:allow)
        session.decide(confirmed,allow:!allow)
        await session.task?.value
        #expect(peer.reviewCalls.count == 3)
        #expect(peer.reviewCalls.allSatisfy { $0["approval"] == .string(first.id.uuidString) })
        #expect(peer.reviewCalls.last?["reviewDigest"] == .string(peer.digest))
        #expect(peer.reviewCalls.last?["allow"] == .bool(allow))
        #expect(peer.requests.compactMap(\.action) == [.browse,.preview])
        #expect((session.preview != nil) == allow)
        #expect(session.pending == nil && !session.canReopen)
    }

    @Test(arguments:["digest","renew","revoke","epoch","network"])
    func closedReviewRequiresSameProof(_ change: String) async throws {
        let peer = Peer()
        let session = await peer.session()
        peer.approval = true
        session.perform(.preview)
        await session.task?.value
        let review = try #require(session.presentedReview)
        session.decide(review,allow:nil)
        switch change {
        case "digest": peer.digest = String(repeating:"b",count:64)
        case "renew": peer.revision = "2"
        case "revoke": peer.status = .denied
        case "epoch": peer.client.invalidate()
        default: peer.inspectionOffline = true
        }
        session.reopen()
        await session.task?.value
        #expect(session.presentedReview == nil && !session.canReopen)
        session.decide(review,allow:true)
        if change == "network" {
            #expect(session.pending?.id == review.id)
            peer.pickupStatus = "waiting"
            await session.pickup(review)
            peer.inspectionOffline = false
            session.reopen()
            await session.task?.value
            #expect(session.presentedReview?.id == review.id)
            peer.pickupStatus = "dispatching"
            await session.pickup(review)
            #expect(session.presentedReview == nil && !session.canReopen)
            peer.pickupStatus = nil
            await session.pickup(review)
            #expect(session.preview?.name == peer.file.name)
        } else {
            await session.revalidate()
            #expect(session.preview == nil)
        }
        #expect(session.pending == nil)
        #expect(peer.requests.compactMap(\.action) == [.browse,.preview])
        #expect(peer.reviewCalls.allSatisfy { $0["allow"] == nil })
    }

    @Test(arguments:[true,false])
    func completedWithoutOutputDoesNotInventAnApprover(_ local: Bool) async throws {
        let peer = Peer()
        let session = await peer.session()
        peer.approval = true
        session.perform(.preview)
        await session.task?.value
        let review = try #require(session.presentedReview)
        peer.loseDecisionReply = local
        peer.pickupStatus = "ok"
        session.decide(review,allow:local ? true : nil)
        await session.task?.value
        #expect(session.pending?.id == review.id && session.presentedReview == nil)
        await session.pickup(review)
        #expect(session.preview == nil && session.pending == nil)
        let result = local ? L10n.text("Completed") + "\n" + L10n.text("Output unavailable or expired.")
            : L10n.text("Completed on another device. The result is no longer available here.")
        #expect(session.notice == result)
        #expect(peer.reviewCalls.compactMap { $0["allow"] } == (local ? [J.bool(true)] : []))
        #expect(peer.reviewCalls.last?["pickup"] == .bool(true))
        #expect(peer.requests.compactMap(\.action) == [.browse,.preview])
    }

    @Test(arguments:[true,false])
    func remoteResultWinsConcurrentClicks(_ reopen: Bool) async throws {
        let peer = Peer()
        let session = await peer.session()
        peer.approval = true
        session.perform(.preview)
        await session.task?.value
        let review = try #require(session.presentedReview)
        if reopen { session.decide(review,allow:nil) }
        peer.delayPickup = true
        let collecting = Task { await session.pickup(review) }
        for _ in 0..<100 where peer.releasePickup == nil { await Task.yield() }
        let release = try #require(peer.releasePickup)
        if reopen { session.reopen() }
        else { session.decide(review,allow:true) }
        release.resume()
        await collecting.value
        await session.task?.value
        #expect(session.preview?.name == peer.file.name && session.pending == nil)
        #expect(peer.reviewCalls.count == 2 && peer.reviewCalls.last?["pickup"] == .bool(true))
        #expect(peer.reviewCalls.allSatisfy { $0["allow"] == nil })
    }

    @Test(arguments:["same","changed","deviceLease","otherPage","newVersion","revoked","completed","unmounted"])
    func returningToFilePageRetainsOnlyReceipt(_ branch: String) async throws {
        let peer = Peer()
        let session = await peer.session()
        let reviews = FileLocationReviews()
        let page = try #require(peer.client.pages("view").first)
        func lease(_ connection: Int) -> WorkspaceRouteLease {
            WorkspaceRouteLease(workspace:peer.workspace,device:peer.device,reset:0,connection:connection)
        }
        session.link(reviews,lease:lease(1),browser:page)
        peer.approval = true
        session.perform(.preview)
        await session.task?.value
        let review = try #require(session.presentedReview)
        let expiry = try #require(session.deadline)
        if branch == "unmounted" { peer.client.invalidate() }
        session.leave()
        if branch == "unmounted" { await peer.client.refresh() }
        #expect(session.directory == nil && session.pending == nil && session.selected == nil)
        session.decide(review,allow:true)
        if branch == "changed" { peer.digest = String(repeating:"b",count:64) }
        if branch == "revoked" { peer.status = .paused }
        if branch == "completed" { peer.decided = "ok" }
        var other = page
        if branch == "otherPage" { other = page.updating("id",.string(UUID().uuidString)) }
        if branch == "newVersion" { other = page.updating("version",.number(3)) }
        let returned = peer.browser()
        returned.link(reviews,lease:lease(branch == "deviceLease" ? 2 : 1),browser:other)
        returned.reload()
        await returned.task?.value
        #expect(returned.directory == nil && returned.selected == nil && returned.presentedReview == nil)
        #expect(peer.reviewCalls.allSatisfy { $0["allow"] == nil && $0["pickup"] == nil })
        if branch == "same" || branch == "unmounted" {
            #expect(returned.pending?.id == review.id && returned.canReopen && returned.deadline == expiry)
            returned.reopen()
            await returned.task?.value
            let active = try #require(returned.presentedReview)
            #expect(active.request.item == nil && active.request.name == nil && active.caption != peer.file.name)
            returned.decide(active,allow:false)
            await returned.task?.value
            #expect(peer.reviewCalls.count == 4 && peer.reviewCalls.last?["allow"] == .bool(false))
            #expect(returned.notice == L10n.text("Permission denied."))
        } else if branch == "completed" {
            #expect(peer.reviewCalls.last?["action"] == .string("pageStatus"))
            #expect(returned.notice == L10n.text("Completed"))
        }
        #expect(returned.pending == nil && !returned.canReopen)
        #expect(peer.reviewCalls.allSatisfy { $0["approval"] == .string(review.id.uuidString) })
        #expect(peer.requests.compactMap(\.action) == [.browse,.preview])
    }

    @Test func expiredReturnPointerNeverReopens() async throws {
        let peer = Peer()
        await peer.client.refresh()
        let page = try #require(peer.client.pages("view").first)
        let lease = WorkspaceRouteLease(workspace:peer.workspace,device:peer.device,reset:0,connection:1)
        let key = FileLocationReviews.Key(lease:lease,area:peer.area,project:nil,browser:peer.page,version:2)
        let reviews = FileLocationReviews()
        reviews.remember(.init(id:UUID(),reference:peer.root.id,provider:peer.root.provider,target:nil,
                               page:peer.page,version:2,digest:peer.digest,deadline:.now),at:key)
        let browser = peer.browser()
        browser.link(reviews,lease:lease,browser:page)
        browser.reload()
        await browser.task?.value
        #expect(!browser.canReopen && browser.pending == nil && browser.deadline == nil)
        #expect(peer.reviewCalls.isEmpty && peer.requests.compactMap(\.action).isEmpty)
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
