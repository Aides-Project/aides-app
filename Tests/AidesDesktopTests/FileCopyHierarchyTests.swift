import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct FileCopyHierarchyTests {
    @Test func receiptMustBelongToTheDisplayedScopeAndDestination() {
        let workspace = Workspace(), from = PairedDevice(name: "Laptop"), to = PairedDevice(name: "Studio")
        workspace.state.devices = [from, to]
        let scope = UUID(), area = UUID(), id = UUID()
        func root(_ device: UUID, _ folder: String) -> FileLocation {
            let ref = FileLocationReference(workspace: scope, area: area, page: UUID(), binding: UUID(), revision: "private")
            return .init(reference: ref, provider: .apple, name: "Files", device: device,
                         root: folder, status: .available, actions: [.read, .create])
        }
        let source = root(from.id, "Input"), target = root(to.id, "Output")
        let review = FileCopyReview(source: source, target: target, origin: from.id, host: to.id,
                                    original: "Report · 1.pdf", destination: "Output", name: "Copy.pdf", bytes: 50,
                                    approval: "private")
        let reply = FileCopyReply(.waiting, id: id, review: review)
        let plan = FileCopyPlan(source: source.id, item: "item", target: target.id, name: "Copy.pdf")
        #expect(FileCopyRequest.prepare(plan).matchesReceipt(reply))
        let wrong = FileCopyPlan(source: source.id, item: "item", target: target.id, name: "Other.pdf")
        #expect(!FileCopyRequest.prepare(wrong).matchesReceipt(reply))
        #expect(reply.belongs(to: target.id))
        let otherArea = FileLocationReference(workspace: scope, area: UUID(), page: UUID(), binding: UUID(), revision: "private")
        #expect(!reply.belongs(to: otherArea))
        let inbox = FileCopyRequest.pending(workspace: scope, area: area, project: nil)
        #expect(!inbox.matchesReceipt(.init(.waiting, pending: [id], recent: [id])))
        let route = workspace.copyRoute(review)
        #expect(route.contains("Laptop") && route.contains("Studio") && route.contains("Output") && route.contains("Copy.pdf"))
        #expect(!route.contains("private") && !route.contains(" · "))
        let twin = root(to.id, "Output")
        let choices = [twin, target]
        #expect(workspace.copyLabel(target, saving: true, among: choices) != workspace.copyLabel(twin, saving: true, among: choices))
        #expect(!workspace.copyLabel(target, saving: true).contains(target.id.binding.uuidString.prefix(8)))
    }
}
