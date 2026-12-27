#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

// Opt-in, isolated AppKit delivery. Never post a global key or mouse event,
// activate another process, consult a saved account or read screen pixels.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_FOLLOW_UP_RENDER"] == "1"))
struct FollowUpInteractionTests {
    @Test func receiptReadbackDoesNotRetargetOrRedeliver() async throws {
        let peer = try FollowWindowPeer()
        defer { peer.close() }
        let workspace = peer.workspace
        let target = try #require(ChatFollowUpTarget(task:peer.task,chat:peer.chat,state:peer.state,
            workspaceID:workspace.currentWorkspaceID, route:ChatModelRoute(peer.model,in:peer.state)))

        peer.loseAcknowledgement = true
        #expect(await workspace.sendFollowUp("Where are we?",to:target,mode:.steer))
        #expect(peer.attempts.count == 1)
        #expect(workspace.state.chatFollowUps.map(\.status) == [.received])

        peer.rejectOnce = true
        #expect(await !workspace.sendFollowUp("Write the summary",to:target,mode:.queue))
        #expect(workspace.state.chatFollowUps.count == 1)
        #expect(await workspace.sendFollowUp("Write the summary",to:target,mode:.queue))
        #expect(peer.attempts.map(\.mode) == [.steer,.queue,.queue])
        let queued = try #require(workspace.state.chatFollowUps.last)
        await workspace.withdrawFollowUp(queued)
        await workspace.withdrawFollowUp(queued)
        #expect(peer.withdrawals == [queued.id])
        #expect(peer.cancellations.isEmpty)
        #expect(workspace.state.tasks.first?.status == .running)

        workspace.state.tasks[0].followUpAttemptID = UUID()
        #expect(await !workspace.sendFollowUp("Late",to:target,mode:.steer))
        workspace.state = peer.state
        workspace.state.supportsChatFollowUps = false
        #expect(await !workspace.sendFollowUp("Legacy",to:target,mode:.queue))
        #expect(peer.attempts.count == 3)
    }
}

/// This is a scripted desktop peer, not a second implementation of the
/// scheduler. Only address this test's URLProtocol, even for a retry.
@MainActor private final class FollowWindowPeer {
    let cursor = SyncCursor(workspaceID:UUID(),generation:UUID(),position:0)
    let device = UUID()
    let origin = Message("Compare the two field notes. Verify the dates before summarizing.",role:.user)
    let model = ModelProfile(name:"Test model",kind:.mock,endpoint:"",model:"context-fixture")
    let workspace = Workspace(preview:true)
    let session: URLSession
    var state = AppState()
    var attempts = [ChatFollowUpRequest]()
    var cancellations = [UUID]()
    var withdrawals = [UUID]()
    var rejectOnce = false
    var loseAcknowledgement = false
    var chat: Chat { state.chats[0] }
    var task: RunSummary { state.tasks[0] }

    init() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FollowWindowTransport.self]
        config.urlCache = nil
        let transport = URLSession(configuration:config)
        session = transport
        let peer = try ServerClient.$testSession.withValue(transport) {
            try ServerClient(endpoint:ServerEndpoint("http://127.0.0.1:51439"),
                credential:.init(token:"synthetic",deviceID:device),requests:ConnectionRequests(revoked:{}))
        }
        workspace.previewPeer(peer,cursor:cursor)
        state.supportsChatFollowUps = true
        state.models = [model]
        var room = Chat(title:"Field notes",role:.task)
        room.modelID = model.id
        room.messages = [origin]
        var parent = RunSummary(title:"Compare notes",chatID:room.id,modelID:model.id,inputMessageID:origin.id)
        parent.status = .running
        parent.followUpAttemptID = UUID()
        state.chats = [room]
        state.tasks = [parent]
        workspace.state = state
        FollowWindowTransport.peer = self
    }

    func close() {
        FollowWindowTransport.peer = nil
        session.invalidateAndCancel()
    }

    func receive(_ command: ChatFollowUpRequest) throws -> Int {
        attempts.append(command)
        guard command.workspaceID == cursor.workspaceID, command.taskID == task.id,
              command.attemptID == task.followUpAttemptID, command.chatID == chat.id,
              command.originMessageID == origin.id, command.expectedRoute.modelID == model.id,
              !command.approveCloud else { return 409 }
        if rejectOnce { rejectOnce = false; return 409 }
        let id = ChatSubmission.messageID(device:device,chat:chat.id,request:command.requestID)
        if !state.chatFollowUps.contains(where: { $0.id == id }) {
            let child = command.mode == .queue ? UUID() : nil
            let receipt = ChatFollowUp(id:id,chatID:chat.id,taskID:task.id,originMessageID:origin.id,
                attemptID:task.followUpAttemptID,mode:command.mode,text:command.text,
                sequence:state.chatFollowUps.count+1,status:child == nil ? .received : .queued,queuedTaskID:child)
            if let child {
                let next = RunSummary(title:"Next",chatID:chat.id,modelID:model.id,id:child,inputMessageID:id)
                state.tasks.append(next)
            }
            state.chatFollowUps.append(receipt)
            state.revision += 1
        }
        if loseAcknowledgement {
            loseAcknowledgement = false
            throw URLError(.networkConnectionLost)
        }
        return 200
    }

    func withdraw(_ input: ChatFollowUpWithdrawal) -> Int {
        guard input.workspaceID == cursor.workspaceID, input.chatID == chat.id, input.taskID == task.id,
              let index = state.chatFollowUps.firstIndex(where: {
                  $0.id == input.id && $0.queuedTaskID == input.queuedTaskID && $0.status == .queued
              }), let row = state.tasks.firstIndex(where:{ $0.id == input.queuedTaskID }) else { return 409 }
        withdrawals.append(input.id)
        state.chatFollowUps[index].status = .withdrawn
        state.tasks[row].status = .cancelled
        state.revision += 1
        return 200
    }
}

private final class FollowWindowTransport: URLProtocol, @unchecked Sendable {
    @MainActor static weak var peer: FollowWindowPeer?
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Task { @MainActor [self] in
            do { try deliver() }
            catch { client?.urlProtocol(self,didFailWithError:error) }
        }
    }

    @MainActor private func deliver() throws {
        guard let peer = Self.peer, let url = request.url, url.host == "127.0.0.1", url.port == 51439,
              request.value(forHTTPHeaderField:"Authorization") == "Bearer synthetic"
        else { throw ServerError.invalidAddress }
        let decoder = AppJSON.decoder()
        var status = 200
        switch (request.httpMethod,url.lastPathComponent) {
        case ("GET","state"): break
        case ("POST","follow-ups") where url.deletingLastPathComponent().lastPathComponent == peer.chat.id.uuidString:
            status = try peer.receive(decoder.decode(ChatFollowUpRequest.self,from:body()))
        case ("POST","withdraw-follow-up"):
            status = try peer.withdraw(decoder.decode(ChatFollowUpWithdrawal.self,from:body()))
        case ("POST","cancel") where url.deletingLastPathComponent().lastPathComponent == peer.task.id.uuidString:
            peer.cancellations.append(peer.task.id)
            peer.state.tasks[0].status = .cancelled
            peer.state.revision += 1
        default: throw ServerError.invalidAddress
        }
        let headers = [ChatPresentationProtocol.header:ChatPresentationProtocol.version,
                       ChatPresentationProtocol.turnHeader:ChatPresentationProtocol.turnVersion,
                       ProjectEditProtocol.header:ProjectEditProtocol.version]
        guard let response = HTTPURLResponse(url:url,statusCode:status,httpVersion:nil,headerFields:headers)
        else { throw ServerError.invalidResponse }
        let data = status == 200 ? try AppJSON.encoder().encode(peer.state) : Data(#"{"message":"Review the target."}"#.utf8)
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() throws -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { throw ServerError.invalidResponse }
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating:0,count:1024)
        while data.count < 8192 {
            let n = stream.read(&buffer,maxLength:1024)
            if n == 0 { return data }
            guard n > 0 else { break }
            data.append(contentsOf:buffer.prefix(n))
        }
        throw ServerError.invalidResponse
    }
}
#endif
