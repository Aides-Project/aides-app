import AidesCore
@testable import AidesDesktop
import Foundation
import Testing

struct ChatComponentBlockTests {
    private let now = Date(timeIntervalSince1970:123456789)
    private let task = UUID(), locator = UUID(), page = UUID()

    private func sample(temporary: Bool = false, partial: Bool = false, editable: Bool = true,
                        extra: ComponentJSON? = nil) -> ComponentChatCard {
        var first = ["items.title":ComponentJSON.string("Task 2"), "items.status":.string("open")]
        first["unapproved"] = extra
        return ComponentChatCard(id:locator, task:task, installation:UUID(), binding:UUID(),
            page:temporary ? nil : page, component:"Demo", operation:"list", source:"Synthetic",
            layout:"list", fields:["items.title","items.status"],
            rows:[first,["items.title":.string("Task 1"),"items.status":.string("done")]],
            partial:partial, createdAt:now, expires:temporary ? now.addingTimeInterval(10) : nil,
            action:editable && !temporary ? "edit" : nil)
    }

    @Test func sortPreservesHostIndexAndEditorIsNeverInferred() {
        let card = sample()
        let sorted = card.order(by:"items.title",descending:false)
        #expect(sorted == [1,0])
        #expect(card.order(by:"items.title",descending:true) == [0,1])
        #expect(card.order(by:"unapproved",descending:true) == [0,1])
        #expect(!card.canComplete(sorted[0]))
        #expect(card.canComplete(sorted[1]))
        #expect(!card.canComplete(2))
        #expect(!sample(temporary:true).canComplete(0))
        #expect(!sample(partial:true).canComplete(0))
        #expect(!sample(editable:false).canComplete(0))
    }

    @Test func onlyCurrentPrivateAndMinimalProjectionIsAccepted() {
        let card = sample(temporary:true)
        let lease = now.addingTimeInterval(15)
        #expect(card.accepts(task:task,locator:locator,privateUntil:lease,now:now))
        #expect(!card.accepts(task:task,locator:locator,privateUntil:lease,now:lease))
        #expect(!card.accepts(task:task,locator:locator,privateUntil:now.addingTimeInterval(2),now:now))
        #expect(!card.accepts(task:UUID(),locator:locator,privateUntil:lease,now:now))
        #expect(!card.accepts(task:task,locator:UUID(),privateUntil:lease,now:now))
        #expect(!sample().accepts(task:task,locator:locator,privateUntil:lease,now:now))
        #expect(!sample(extra:.string("x")).accepts(task:task,locator:locator,privateUntil:nil,now:now))
    }

    @Test func pageRequiresExactInstallationAndConnector() {
        let card = sample()
        let view: ComponentJSON = .object(["id":.string(page.uuidString), "kind":.string("view"),
            "enabled":.bool(true),"installation":.string(card.installation.uuidString),
            "connector":.string(card.binding.uuidString)])
        #expect(card.matches(view))
        for key in ["id","installation","connector"] {
            #expect(!card.matches(view.updating(key,.string(UUID().uuidString))))
        }
        #expect(!card.matches(view.updating("kind",.string("widget"))))
        #expect(!card.matches(view.updating("enabled",.bool(false))))
    }

    @Test func reviewAndConfirmationShareOnlyGestureAndDigest() {
        let gesture = ChatCardGesture(index:1)
        let request = gesture.body(.review)
        #expect(request.objectValue?.count == 3)
        #expect(request.text("phase") == "review")
        #expect(request["index"] == .number(1))
        #expect(request["requestID"] != ChatCardGesture(index:1).body(.review)["requestID"])
        let detail: ComponentJSON = .object(["operation":.string("save"),"effects":.array([.string("update")]),
            "target":.string("Synthetic"),"arguments":.string("{}")])
        let response: ComponentJSON = .object(["status":.string("waiting"),"reviewDigest":.string("digest"),
            "summary":.string("save\nupdate\nSynthetic\n\n\n{}"),"review":detail])
        #expect(ChatCardReview(gesture,response)?.digest == "digest")
        #expect(ChatCardReview(gesture,response.updating("summary",.string("forged"))) == nil)
        #expect(ChatCardReview(gesture,response.updating("reviewDigest",nil)) == nil)
        for phase in [ChatCardGesture.Phase.confirm("digest"),.deny("digest")] {
            let approval = gesture.body(phase)
            #expect(approval.objectValue?.count == 4)
            #expect(approval["requestID"] == request["requestID"])
            #expect(approval["index"] == request["index"])
            #expect(approval.text("reviewDigest") == "digest")
            #expect(approval.text("phase") == (phase == .deny("digest") ? "deny" : "confirm"))
        }
    }

    @Test @MainActor func lostResponseChecksOnlyReceiptAndNeverResends() async throws {
        let gesture = ChatCardGesture(index:0)
        var requests = [ComponentJSON]()
        let response = try await gesture.send(.confirm("digest")) { payload in
            requests.append(payload)
            if requests.count == 1 { throw URLError(.networkConnectionLost) }
            return .object(["status":.string("ok"),"timestamp":.number(123456789)])
        }
        #expect(requests == [gesture.body(.confirm("digest")),gesture.body(.receipt)])
        let receipt = ChatCardReceipt(gesture,response)
        #expect(receipt.status == "ok")
        #expect(receipt.time == now)
        #expect(receipt.id == gesture.id)
        #expect(ChatCardReceipt(gesture,response.updating("timestamp",nil)).status == "unknown")
        #expect(ChatCardReceipt(gesture,response.updating("status",.string("dispatching"))).status == "unknown")
        requests = []
        do {
            _ = try await gesture.send(.confirm("digest")) {
                requests.append($0)
                throw ServerError.response(status:409,message:"conflict")
            }
            Issue.record("A conflicting edit must not succeed.")
        } catch {}
        #expect(requests == [gesture.body(.confirm("digest"))])
        requests = []
        let unknown = try await gesture.send(.confirm("digest")) {
            requests.append($0)
            if requests.count == 1 { throw URLError(.networkConnectionLost) }
            throw ServerError.response(status:409,message:"unavailable")
        }
        #expect(requests == [gesture.body(.confirm("digest")),gesture.body(.receipt)])
        #expect(ChatCardReceipt(gesture,unknown).status == "unknown")
    }
}
