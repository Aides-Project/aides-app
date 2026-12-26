import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatHandoffTests {
    @Test func jumpingRequiresTheExactLiveConversationAndMessage() {
        let owner = Area(name: "Home office", icon: .book, sortOrder: 0)
        let project = Project(name: "Synthetic", areaID: owner.id)
        var chat = Chat(title: "From other Areas", role: .task, projectID: project.id, areaID: owner.id)
        let message = Message("Aides handoff", role: .user)
        chat.messages = [message, Message("Another request", role: .user)]
        let link = HandoffNotice.Destination(chat: chat.id, message: message.id)
        var state = AppState()
        state.areas = [owner]
        state.chats = [chat]
        #expect(ChatMessageNavigation.resolve(link, in: state) == nil)
        state.projects = [project]
        #expect(ChatMessageNavigation.resolve(link, in: state) == .area(owner.id))
        #expect(ChatMessageNavigation.resolve(.init(chat: chat.id, message: UUID()), in: state) == nil)
        state.chats[0].messages.append(message)
        #expect(ChatMessageNavigation.resolve(link, in: state) == nil)
        state.chats[0].messages.removeLast()
        state.chats[0].archivedAt = .now
        #expect(ChatMessageNavigation.resolve(link, in: state) == nil)
        state.chats = [chat, chat]
        #expect(ChatMessageNavigation.resolve(link, in: state) == nil)
        state.chats = [chat]
        state.areas = []
        #expect(ChatMessageNavigation.resolve(link, in: state) == nil)
    }

    @Test func onlyActiveAuthorizedTargetsExposeTaskApproval() {
        let link = HandoffNotice.Destination(chat: UUID(), message: UUID())
        let statuses: [HandoffNotice.Status] = [.needsModel, .needsAuthorization, .delivered, .processing,
            .awaitingApproval, .failed, .unknown, .interrupted, .cancelled, .declined, .completed]
        for status in statuses {
            let incoming = HandoffNotice(status: status, incoming: true, destination: link, action: .pauseRule)
            #expect(incoming.showsTask == [.delivered, .processing, .awaitingApproval].contains(status))
            #expect(!HandoffNotice(status: status, incoming: false, destination: link).showsTask)
            let revoked = HandoffNotice(status: status, incoming: true)
            #expect(!revoked.showsTask && revoked.actionLabel == nil)
            #expect(!revoked.progressLabel.isEmpty)
        }
        let labels = statuses.map { HandoffNotice(status: $0, incoming: true).progressLabel }
        #expect(Set(labels).count == statuses.count)
    }
}
