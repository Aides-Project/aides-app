import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct SelectionGrantTests {
    @Test func projectsOnlyTheUserSelection() throws {
        let page = "private header 选词📖 private footer"
        let excerpt = try #require(SelectionExcerpt(page,range:(page as NSString).range(of:"选词📖")))
        #expect(excerpt.text == "选词📖")
        #expect(excerpt.attachment.text == excerpt.text)
        #expect(excerpt.attachment.name == "selection.txt")
        #expect(SelectionExcerpt("📖",range:NSRange(location:1,length:1)) == nil)
        #expect(SelectionExcerpt(page,range:NSRange(location:NSNotFound,length:1)) == nil)
        #expect(SelectionExcerpt(" ",range:NSRange(location:0,length:1)) == nil)
        #expect(SelectionExcerpt(page,range:NSRange(location:1,length:Int.max)) == nil)
        #expect(SelectionExcerpt("a\u{202a}",range:NSRange(location:0,length:2)) == nil)
        let long = String(repeating:"a",count:257)
        #expect(SelectionExcerpt(long,range:NSRange(location:0,length:257))?.canLookUp == false)
        var card = SelectionCard(excerpt)
        #expect(card.input(revision:4) == nil)
        card.answer = "$state.hidden"
        let input = try #require(card.input(revision:4))
        #expect(input["revision"]?.intValue == 4)
        let row = try #require(input.items("records").first)
        #expect(row.text("question") == excerpt.text)
        #expect(row.text("answer") == "$state.hidden")
        #expect(Set(row.objectValue?.keys.map { $0 } ?? []) == SelectionCard.fields)
        #expect(!input.prettyJSON.contains("private"))
        card.answer = String(repeating:"x",count:1201)
        #expect(card.input(revision:4) == nil)
    }

    @Test func boundTargetsAreExactAndRevocationInvalidates() async throws {
        let f = Fixture()
        await f.client.refresh()
        let target = try #require(f.client.selectionTargets(.flashcards).first)
        #expect(target.revision == 4)
        #expect(f.client.selectionTargets(.translator).isEmpty)
        #expect(f.client.selectionTargets(.dictionary).isEmpty)
        for bad in [
            f.page.updating("area",.string(UUID().uuidString)),
            f.page.updating("projects",.array([.string(UUID().uuidString)])),
            f.page.updating("enabled",.bool(false)), f.page.updating("connectorVersion",.number(1)),
            f.page.updating("expires",.number(1)), f.page.updating("installation",.string("other"))
        ] {
            f.overridePage = bad
            await f.client.refresh(force:true)
            #expect(f.client.selectionTargets(.flashcards).isEmpty)
        }
        f.overridePage = nil
        f.fault = "legacy"
        await f.client.refresh(force:true)
        #expect(f.client.selectionTargets(.flashcards).count == 1)
        for key in ["disabled","revoked","unofficial","old","reader","foreign","missing","stale","wrongAccount"] {
            f.fault = key
            await f.client.refresh(force:true)
            #expect(f.client.selectionTargets(.flashcards).isEmpty, "unexpected access after \(key)")
        }
        f.client.invalidate()
        #expect(f.client.selectionTargets(.flashcards).isEmpty)
    }

    @Test func olderHostsAndRestrictedContentCannotPersistOrSwitchToCloud() async throws {
        let f = Fixture()
        for fault in ["oldHost","restricted","unknown","default","cloud","appleDenied","appleAllowed","document","outbound"] {
            f.fault = fault
            await f.client.refresh(force:true)
            let allowed = !["oldHost","restricted","unknown"].contains(fault)
            #expect(f.client.selectionMayRetain(from:f.page) == allowed)
            #expect(f.client.selectionAllowsCloud(from:f.page) == ["cloud","appleAllowed","outbound"].contains(fault))
            if !allowed {
                #expect(throws:(any Error).self) { try f.client.selectionFields(f.page,[:]) }
            }
            #expect(try f.client.selectionFields(nil,[:]).isEmpty)
        }
    }

    @Test func cardApprovalIsOneShotAndPinnedToTheSameGrant() async throws {
        let f = Fixture()
        await f.client.refresh()
        let target = try #require(f.client.selectionTargets(.flashcards).first)
        let handoff = SelectionHandoff(client:f.client,source:f.page,target:target,connected:{ true })
        let selection = try #require(SelectionExcerpt("private word",range:NSRange(location:8,length:4)))
        var card = SelectionCard(selection)
        card.answer = "an answer"
        let review = SelectionCardReview(handoff)
        f.reply = { body in
            if body["action"] == .string("page") {
                return .object(["page":.object(["actions":.array([.object([
                    "id":.string("selection-save"),"operation":.string("save")])])])])
            }
            if body["action"] == .string("invoke") {
                return .object(["status":.string("waiting"),"summary":.string("Review"),"approval":body["requestID"]!])
            }
            return .object(["status":.string("ok"),"data":.object(["changed":.number(1),"revision":.number(5)])])
        }
        #expect(f.requests.isEmpty)
        await review.submit(card)
        await review.submit(card)
        let pending = try #require(review.pending)
        #expect(f.requests.map { $0["action"]?.stringValue ?? "" } == ["page","page","invoke"])
        let body = try #require(f.requests.last)
        #expect(body["input"] == card.input(revision:4))
        #expect(body["binding"] == target.page["id"])
        #expect(body["area"] == .string(f.area.uuidString))
        #expect(body["source"] == .string("selection-save"))
        #expect(body["selectionSource"]?.text("page") == f.page.fieldID)
        #expect(body["selectionSource"]?.objectValue?.count == 6)
        #expect(body["selectionGrant"] == nil)
        await review.decide(pending,allow:true)
        await review.decide(pending,allow:true)
        #expect(f.requests.filter { $0["action"] == .string("approve") }.count == 1)
        #expect(f.requests.last?["approval"] == pending["approval"])
        #expect(review.message == L10n.text("Flashcard added."))
        let stale = SelectionCardReview(handoff)
        await stale.submit(card)
        let old = try #require(stale.pending)
        f.client.invalidate()
        await f.client.refresh()
        #expect(!handoff.current)
        await stale.decide(old,allow:true)
        #expect(f.requests.filter { $0["action"] == .string("approve") }.count == 1)
    }

    @MainActor final class Fixture {
        typealias JSON = ComponentJSON
        let workspace = UUID()
        let area = UUID()
        let package = UUID()
        let generation = UUID()
        let dataset = UUID()
        var fault = ""
        var overridePage: JSON?
        var requests = [ComponentClient.Payload]()
        lazy var client = ComponentClient(area:area) { [unowned self] body in
            if body["action"] == .string("catalog") { return try self.catalog() }
            self.requests.append(body)
            return try self.reply(body)
        }
        var reply: (ComponentClient.Payload) throws -> JSON = { _ in throw ServerError.invalidResponse }
        var page: JSON {
            .object(["id":.string("view"),"kind":.string("view"),"area":.string(area.uuidString),
                     "installation":.string(package.uuidString),"entry":.string("flashcards"),"enabled":.bool(true),
                     "version":.number(1),"connector":.string("source"),"connectorVersion":.number(2)])
        }
        func catalog() throws -> JSON {
            let spec = JSON.object(["id":.string("flashcards"),"version":.number(fault == "old" ? 1 : 2)])
            let operation = try JSONDecoder().decode(JSON.self,from:Data("""
            {"id":"save","effects":["create","update"],"availability":["view"],
             "execution":{"adapter":"storage","action":"commit","slot":"flashcards","collection":"flashcards"},
             "input":{"properties":{"records":{"items":{"required":["id","question","answer","interval","nextDate"]}}}}}
            """.utf8))
            let definition = JSON.object(["datasets":.array([spec]),"operations":.array([operation])])
            let item = JSON.object(["id":.string(package.uuidString),"official":.bool(fault != "unofficial"),
                            "source":.string("github"),"ownerID":.number(368857922),"repositoryID":.number(1),
                            "manifest":.object(["id":.string("flashcards")]),"generation":.string(generation.uuidString),
                            "memberAreas":.array(fault == "revoked" ? [] : [.string(area.uuidString)]),
                            "connectors":.object(["flashcards":definition])])
            let grant = JSON.object(["dataset":.string(dataset.uuidString),
                           "permissions":.array(fault == "reader" ? [.string("read")] : [.string("read"),.string("manage")])])
            var connector = JSON.object(["id":.string("source"),"kind":.string("connector"),"entry":.string("flashcards"),
                            "version":.number(2),"area":.string(area.uuidString),"installation":.string(package.uuidString),
                            "enabled":.bool(true),"slots":.object(["flashcards":grant]),
                            "operations":.array(fault == "missing" ? [] : [.string("save")])])
            if fault != "unknown" { connector = connector.updating("selectionRestricted",.bool(fault == "restricted")) }
            if fault != "default" { connector = connector.updating("eligible",.bool(true)) }
            if fault.hasPrefix("apple") {
                connector = connector.updating("apple",.object(["cloud":.bool(fault == "appleAllowed")]))
            }
            if fault == "outbound" {
                let permissions = grant.updating("permissions",.array([.string("read"),.string("outbound")]))
                connector = connector.updating("slots",.object(["documents":permissions]))
            }
            if fault == "legacy" { connector = connector.updating("slots",nil).updating("dataset",.string(dataset.uuidString)) }
            if fault == "wrongAccount" { connector = connector.updating("connection",.string("other")) }
            let set = JSON.object(["id":.string(dataset.uuidString),"area":.string(area.uuidString),
                          "documents":.bool(["document","outbound"].contains(fault)),
                          "revision":.number(4),"manager":.string(fault == "foreign" ? "other" : package.uuidString),
                          "definition":fault == "stale" ? .null : spec])
            return .object(["revision":.number(7),"memberships":.bool(true),"selectionHandoffs":.bool(fault != "oldHost"),"areaEnabled":.bool(fault != "disabled"),
                "workspaceID":.string(workspace.uuidString),"datasets":.array([set]),
                "bindings":.array([overridePage ?? page,connector]),"installations":.array([item])])
        }
    }
}
