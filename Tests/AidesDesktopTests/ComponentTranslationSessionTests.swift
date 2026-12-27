import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentTranslationSessionTests {
    @MainActor final class Fixture {
        typealias JSON = ComponentJSON
        let area = UUID()
        let pin = String(repeating:"a",count:64)
        let digest = String(repeating:"b",count:64)
        var app = AppState()
        var replies: [ComponentClient.Payload] = []
        var hold = false
        var paused: CheckedContinuation<Void,Never>?
        var pageReads = 0
        var partial = false
        var pickupStatus: String?
        let appleTarget = UUID()
        var languageStatus = "installed"
        var appleFailure: String?
        var appleActions = ["availability", "translate", "download"]
        var wrongTarget = false
        var dispatchedRemotely = false
        var spoof = false
        var mismatch = false
        var modelInput = JSON.null
        var operation = ""
        var connector: JSON
        var page: ComponentPage
        var binding: JSON {
            .object(["id":.string("page"),"kind":.string("view"),"entry":.string("translate"),
                     "version":.number(3),"area":.string(area.uuidString),"installation":.string("pkg"),
                     "enabled":.bool(true),"connector":.string("source"),"connectorVersion":.number(2)])
        }
        var catalog: JSON {
            var access = JSON.object(["id":.string("source"),"kind":.string("connector"),"entry":.string("translation"),
                "version":.number(2),"area":.string(area.uuidString),"installation":.string("pkg"),
                "enabled":.bool(true),"operations":.array(connector.items("operations").map { .string($0.fieldID) })])
            if page.action("availability") != nil {
                let apple = JSON.object(["profile": .string("apple.translation"),
                    "device": .string(appleTarget.uuidString), "revision": .number(2),
                    "actions": .array(appleActions.map(JSON.string))])
                access = access.updating("apple", apple).updating("resources", .array([.string("source"), .string("apple")]))
            }
            let item = JSON.object(["id":.string("pkg"),"connectors":.object(["translation":connector]),
                "locales":.object(page.copy.tables),
                "presentations":.object(["view.translate":.number(4)])])
            return .object(["revision":.number(1),"bindings":.array([binding,access]),"installations":.array([item])])
        }
        lazy var client = ComponentClient(area:area) { [unowned self] in try await self.deliver($0) }

        init(package: URL? = nil, language: String = "en", apple: Bool = false) throws {
            app.models = [ModelProfile(name:"Demo",kind:.mlx,endpoint:"",model:"fixture",downloadAvailable:true)]
            if let package {
                func read(_ file: String) throws -> JSON {
                    try JSONDecoder().decode(JSON.self,from:Data(contentsOf:package.appending(path:file)))
                }
                connector = try UnpackedComponentFixture(at: package).connector("translation")
                page = try ComponentPage(read("views/translate.json"),
                    tables:["en":read("locales/en.json"),"zh-Hans":read("locales/zh-Hans.json")],preferences:[language])
            } else {
                var operations: [JSON] = [
                    ("translate-text","model","generate","translation"),
                    ("list-files","file","list",""),("prepare-text","format","transform","text"),
                    ("save-copy","file","create","")
                ].map { id,cap,verb,profile in
                    var execution = JSON.object(["adapter":.string("host"),"capability":.string(cap),
                        "version":.number(1),"action":.string(verb)])
                    if !profile.isEmpty { execution = execution.updating("profile",.object(["id":.string(profile)])) }
                    let effects = cap == "model" ? ["execute","outbound"] : [verb == "create" ? "create" : "read"]
                    return .object(["id":.string(id),"availability":.array([.string("view")]),
                                    "effects":.array(effects.map(JSON.string)),"execution":execution])
                }
                if apple {
                    for id in appleActions {
                        let route = try #require(AppleRoute.resolve(profile: "apple.translation", operation: id))
                        let execution = JSON.object(["adapter": .string("host"), "capability": .string("apple"),
                            "version": .number(1), "action": .string(route.action),
                            "profile": .object(["id": .string(route.profile)])])
                        let schema = JSON.object(["type": .string("object"), "additionalProperties": .bool(false)])
                        operations.append(.object(["id": .string(id), "execution": execution,
                            "availability": .array(route.callers.sorted().map(JSON.string)),
                            "effects": .array(route.effects.sorted().map(JSON.string)),
                            "resources": .array([.string("apple")]), "input": schema, "output": schema]))
                    }
                }
                connector = .object(["operations":.array(operations)])
                let actions = operations.map { JSON.object(["id":.string($0.fieldID),"operation":.string($0.fieldID)]) }
                page = try ComponentPage(.object(["title":.string("Page"),"layout":.array([.object(["type":.string("text")])]),
                    "actions":.array(actions),"state":.object(["model":.string(UUID().uuidString),"text":.string("spoof")])]))
            }
        }

        func session() async -> TranslationSession {
            await client.refresh(force:true)
            let value = TranslationSession(client:client,binding:binding,page:page,app:{ [unowned self] in self.app },connected:{ true })
            #expect(value.draft.model == nil && value.draft.text.isEmpty)
            if value.hasEnginePicker { value.choose(.localAI) }
            value.draft.model = app.models[0].id
            value.draft.target = "zh-Hans"
            value.draft.text = "Good morning\nprivate\nGood evening"
            value.draft.segments = TranslationSegment.lines(value.draft.text)
            value.draft.selected = ["t0","t2"]
            return value
        }

        private func deliver(_ body: ComponentClient.Payload) async throws -> JSON {
            if body["action"] == .string("catalog") { return catalog }
            if body["action"] == .string("page") {
                pageReads += 1
                return .object(["page":page.content])
            }
            replies.append(body)
            func ok(_ value: JSON) -> JSON { .object(["status":.string("ok"),"data":value]) }
            func translated(_ input: JSON) async -> JSON {
                if hold { await withCheckedContinuation { paused = $0 } }
                if let appleFailure { return .object(["status": .string("failed"), "appleFailure": .string(appleFailure)]) }
                let status = operation == "availability" ? languageStatus : "installed"
                return ok(input.updating("engine", .string("apple")).updating("status", .string(status))
                    .updating("text", operation == "translate" ? .string("早上好\n晚上好") : nil))
            }
            if body["action"] == .string("invoke") {
                operation = body["operation"]?.stringValue ?? ""
                guard let input = body["input"], let request = body["requestID"] else { throw ServerError.invalidResponse }
                if ["availability", "translate"].contains(operation) { return await translated(input) }
                if operation == "download" {
                    modelInput = input
                    return .object(["status": .string("waiting"), "approval": request, "summary": .string("Download"),
                        "pickup": .bool(true), "originDevice": .string(UUID().uuidString),
                        "executionDevice": .string((wrongTarget ? UUID() : appleTarget).uuidString)])
                }
                if operation == "list-files" {
                    let file = JSON.object(["kind":.string("external"),"name":.string("notes.pdf"),"handle":.string(pin)])
                    return ok(.object(["directory":.string(pin),"items":.array([file,file.updating("kind",.string("managed"))])]))
                }
                if operation == "inspect-pdf" {
                    let page = JSON.object(["page":.number(2),"text":.string("private\nGood evening")])
                    return ok(.object(["result":.object(["canCopy":.bool(true),"pages":.array([page])])]))
                }
                if operation == "prepare-text" {
                    return ok(.object(["file":.object(["kind":.string("staged"),"name":.string("copy.txt"),
                        "handle":.string(pin),"digest":.string(digest)])]))
                }
                if operation.hasPrefix("translate-") { modelInput = input }
                return .object(["status":.string("waiting"),"approval":spoof ? .string(UUID().uuidString) : request,
                                "summary":.string("Review")]).updating("pickup", pickupStatus == nil ? nil : .bool(true))
            }
            guard body["action"] == .string("approve") else { throw ServerError.invalidResponse }
            if body["pickup"] == .bool(true) {
                #expect(body["allow"] == nil && body["cancel"] == nil)
                if let status = pickupStatus, status != "ok" {
                    return .object(["status": .string(status)])
                }
            }
            if body["cancel"] == .bool(true), let active = body["appleOperation"] {
                #expect(active == .string(operation) && body["allow"] == nil)
                paused?.resume()
                paused = nil
                return .object(["status": .string(operation == "download" ? "unknown" : "cancelled")])
            }
            if body["allow"] == .bool(false) {
                if dispatchedRemotely { throw ServerError.response(status: 409, message: "Already dispatched") }
                paused?.resume()
                paused = nil
                return .object(["status":.string(hold ? "cancelled" : "denied")])
            }
            if operation == "download" { return await translated(modelInput) }
            if hold { await withCheckedContinuation { paused = $0 } }
            if operation == "save-copy" {
                let row = JSON.object(["index":.number(0),"status":.string("ok"),"name":.string("copy.txt"),
                                       "digest":.string(mismatch ? pin : digest)])
                return ok(.object(["receipt":body["approval"] ?? .null,"items":.array([row])]))
            }
            let rows = modelInput.strings("selection").map { key in
                if partial, key == "t2" {
                    return JSON.object(["id":.string(key),"source":.string("Good evening"),
                                        "text":.string(""),"status":.string("failed")])
                }
                return JSON.object(["id":.string(key),"source":.string(key == "t0" ? "Good morning" : "Good evening"),
                             "text":.string(key == "t0" ? "早上好" : "晚上好"),"status":.string("ok")])
            }
            return ok(.object(["items":.array(rows),"source":.string("en"),"target":.string("zh-Hans"),
                "inputTokens":.number(18),"outputTokens":.number(6),"reported":.bool(true)]))
        }
    }

    func waitFor(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(for:.milliseconds(10))
        }
        try #require(predicate())
    }

    @Test func promptOnceAndCancelInFlight() async throws {
        let fixture = try Fixture()
        fixture.hold = true
        let session = await fixture.session()
        #expect(fixture.client.usesTranslation(fixture.binding))
        session.translate()
        session.translate()
        try await waitFor { session.waiting != nil }
        #expect(fixture.replies.count == 1)
        let review = try #require(session.waiting)
        session.decide(review,allow:true)
        session.decide(review,allow:true)
        try await waitFor { fixture.paused != nil }
        session.cancel()
        try await waitFor { !session.busy }
        #expect(session.result == nil)
        #expect(fixture.replies.compactMap { $0["allow"]?.boolValue } == [true,false])
        #expect(fixture.replies.last?["cancel"] == .bool(true))
        for body in fixture.replies {
            #expect(body["binding"] == fixture.binding["id"] && body["version"] == .number(3))
            #expect(body["area"] == .string(fixture.area.uuidString) && body["presentationVersion"] == .number(4))
            #expect((body["approval"] ?? body["requestID"]) == review["approval"])
        }
    }

    @Test(arguments: ["ok", "denied", "failed", "unknown", "cancelled"])
    func remoteDecisionResolvesTheOriginalSheetWithoutDispatchingAgain(_ status: String) async throws {
        let fixture = try Fixture()
        fixture.pickupStatus = status
        let session = await fixture.session()
        session.translate()
        try await waitFor { session.waiting != nil }
        let review = try #require(session.waiting)
        await session.pickup(review, interval: .zero)
        session.decide(review, allow: false)
        try await waitFor { !session.busy }
        #expect(session.waiting == nil)
        #expect((session.result != nil) == (status == "ok"))
        #expect(session.uncertain == (status == "unknown"))
        #expect(fixture.replies.count == 2)
        #expect(fixture.replies.last?["pickup"] == .bool(true))
        #expect(fixture.replies.allSatisfy { $0["allow"] == nil })
    }

    @Test(arguments:["deny","spoof","disabled","closed","revoked"])
    func noDispatchOnInvalidReview(_ mode: String) async throws {
        let fixture = try Fixture()
        fixture.spoof = mode == "spoof"
        let session = await fixture.session()
        session.translate()
        try await waitFor { session.waiting != nil || !session.busy }
        if let review = session.waiting {
            if mode == "disabled" { fixture.app.models = [] }
            if mode == "closed" { session.close() }
            if mode == "revoked" { fixture.client.invalidate() }
            session.decide(review,allow:mode != "deny")
        }
        try await waitFor { !session.busy }
        #expect(session.result == nil)
        #expect(!fixture.replies.contains { $0["allow"] == .bool(true) })
        if ["closed","revoked"].contains(mode) { #expect(session.draft.text.isEmpty) }
    }

    @Test func retryOnlyFailedPassagesWithRevisedGlossary() async throws {
        let fixture = try Fixture()
        fixture.partial = true
        let session = await fixture.session()
        session.translate()
        try await waitFor { session.waiting != nil }
        session.decide(try #require(session.waiting),allow:true)
        try await waitFor { !session.busy }
        #expect(session.result?.failed == ["t2"])
        session.result?.edits["t0"] = "早安"
        session.draft.terms = [.init(source:"Good evening",target:"晚上好")]
        fixture.partial = false
        session.translate()
        try await waitFor { session.waiting != nil }
        #expect(fixture.modelInput.text("text") == "\n\nGood evening")
        #expect(fixture.modelInput.strings("selection") == ["t2"])
        #expect(fixture.modelInput.text("source") == "en")
        #expect(fixture.modelInput.items("glossary").first?.text("target") == "晚上好")
        session.decide(try #require(session.waiting),allow:true)
        try await waitFor { !session.busy }
        #expect(session.result?.plain == "早安\n晚上好" && session.result?.usage.count == 2)
    }

    @Test(arguments:[false,true])
    func newCopyRequiresExactReceipt(_ mismatch: Bool) async throws {
        let fixture = try Fixture()
        fixture.mismatch = mismatch
        let session = await fixture.session()
        session.translate()
        try await waitFor { session.waiting != nil }
        session.decide(try #require(session.waiting),allow:true)
        try await waitFor { !session.busy }
        #expect(session.result?.plain == "早上好\n晚上好")
        session.result?.edits["t2"] = "晚安"
        session.outputName = "copy"
        session.export()
        try await waitFor { session.waiting != nil }
        let staged = try #require(fixture.replies.first { $0["operation"] == .string("prepare-text") })
        #expect(staged["input"]?["params"]?.text("text") == "早上好\n晚安")
        #expect(staged["input"]?["handle"] == nil)
        session.decide(try #require(session.waiting),allow:true)
        try await waitFor { !session.busy }
        #expect(fixture.replies.compactMap { $0["operation"]?.stringValue } ==
            ["translate-text","list-files","prepare-text","save-copy"])
        #expect(session.saved == (mismatch ? nil : "copy.txt"))
        #expect(session.uncertain == mismatch)
    }
}

extension ComponentTranslationSessionTests {
    @Test func explicitEngineSelectionAndOneShotPrefill() async throws {
        let fixture = try Fixture(apple: true)
        let route = CloudConnection(method: .openAIKey, isEnabled: true)
        fixture.app.cloudConnections = [route]
        fixture.app.models.append(ModelProfile(name: "Demo", kind: route.method.kind, endpoint: "", model: "mock",
                                               hasCredential: true, connectionID: route.id))
        await fixture.client.refresh(force: true)
        let session = TranslationSession(client: fixture.client, binding: fixture.binding, page: fixture.page,
                                         app: { fixture.app }, connected: { true })
        session.prefill("First\nSecond")
        session.prefill("Spoof")
        #expect(session.draft.text == "First\nSecond" && session.draft.selected == ["t0", "t1"])
        #expect(session.engine == nil && session.models.isEmpty && session.input == nil && fixture.replies.isEmpty)
        session.draft.target = "fr"
        for engine in [TranslationSession.Engine.localAI, .cloudAI] {
            session.choose(engine)
            #expect(session.models.count == 1 && session.draft.model == nil)
            session.draft.model = session.models.first?.id
            #expect(session.input?.text("destination") == (engine == .localAI ? "local" : "cloud"))
        }
        fixture.app.cloudConnections?[0].isEnabled = false
        #expect(session.models.isEmpty && session.input == nil)
        session.choose(.apple)
        #expect(session.draft.model == nil && session.input == nil && session.draft.source.isEmpty)
        session.translate()
        #expect(fixture.replies.isEmpty && session.appleDevice == fixture.appleTarget)
        session.close()
        session.prefill("Should not reappear")
        #expect(session.draft.text.isEmpty)
    }

    @Test(arguments: ["installed", "supported", "unsupported", "bad", "offline"])
    func checkedPairAndApprovedDownload(_ status: String) async throws {
        let fixture = try Fixture(apple: true)
        let session = await fixture.session()
        fixture.languageStatus = status
        if status == "offline" { fixture.appleFailure = status }
        session.choose(.apple)
        session.draft.source = "en"
        session.checkLanguages(download: true)
        session.translate()
        #expect(fixture.replies.isEmpty)
        session.checkLanguages()
        try await waitFor { !session.busy }
        #expect(fixture.replies.count == 1 && fixture.replies.first?["input"]?.objectValue?.count == 2)
        #expect(session.availability == TranslationLanguages.Availability(rawValue: status))
        if status == "supported" {
            session.checkLanguages(download: true)
            try await waitFor { session.waiting != nil }
            #expect(fixture.replies.last?["input"] == fixture.replies.first?["input"])
            #expect(fixture.replies.last?["operation"] == .string("download"))
            session.decide(try #require(session.waiting), allow: true)
            try await waitFor { !session.busy }
            #expect(session.availability == .installed && fixture.replies.count == 3)
        }
        session.translate()
        try await waitFor { !session.busy }
        if ["supported", "installed"].contains(status) {
            #expect(session.result?.plain == "早上好\n晚上好" && session.result?.usage.isEmpty == true)
            let input = try #require(fixture.replies.last?["input"])
            #expect(input == fixture.replies.first?["input"]?.updating("text", .string("Good morning\nGood evening")))
        } else {
            #expect(session.result == nil && fixture.replies.count == 1)
        }
        #expect(fixture.replies.allSatisfy { $0["operation"] != .string("translate-text") })
    }

    @Test(arguments: ["deny", "wrongTarget", "pairChanged", "closed", "missingGrant", "peer"])
    func downloadOnlyOnMatchingReview(_ mode: String) async throws {
        let fixture = try Fixture(apple: true)
        if mode == "missingGrant" { fixture.appleActions.removeLast() }
        fixture.wrongTarget = mode == "wrongTarget"
        let session = await fixture.session()
        fixture.languageStatus = "supported"
        session.choose(.apple)
        session.draft.source = "en"
        session.checkLanguages()
        try await waitFor { !session.busy }
        session.checkLanguages(download: true)
        try await waitFor { session.waiting != nil || !session.busy }
        if mode == "missingGrant" {
            #expect(fixture.replies.count == 1)
            return
        }
        if mode != "wrongTarget" {
            let review = try #require(session.waiting)
            if mode == "closed" { session.close() }
            if mode == "pairChanged" { session.draft.target = "fr" }
            if mode == "peer" { await session.pickup(review, interval: .zero) }
            session.decide(review, allow: mode != "deny")
        }
        try await waitFor { !session.busy }
        #expect(!fixture.replies.contains { $0["allow"] == .bool(true) })
        #expect(fixture.replies.count == 3)
        #expect(session.availability == (mode == "peer" ? .installed : nil))
        session.checkLanguages(download: true)
        #expect(!session.busy)
    }

    @Test(arguments: ["download", "availability", "translate"])
    func stopAppleWorkAndDiscardLateSuccess(_ operation: String) async throws {
        let fixture = try Fixture(apple: true)
        let session = await fixture.session()
        session.choose(.apple)
        session.draft.source = "en"
        fixture.languageStatus = operation == "download" ? "supported" : "installed"
        if operation != "availability" {
            session.checkLanguages()
            try await waitFor { !session.busy }
        }
        fixture.hold = true
        if operation == "translate" { session.translate() }
        else { session.checkLanguages(download: operation == "download") }
        if operation == "download" {
            try await waitFor { session.waiting != nil }
            session.decide(try #require(session.waiting), allow: true)
        }
        try await waitFor { fixture.paused != nil }
        if operation == "translate" { session.close() } else { session.cancel() }
        try await waitFor { !session.busy }
        #expect(fixture.replies.last?["appleOperation"] == .string(operation))
        #expect(fixture.replies.last?["approval"] == fixture.replies.first { $0["operation"] == .string(operation) }?["requestID"])
        #expect(session.result == nil && session.availability == nil)
        if operation == "translate" { #expect(session.draft.text.isEmpty) }
        if operation == "download" { #expect(session.message != nil) }
    }
}

extension ComponentTranslationSessionTests {
    @Test func dismissDuringPeerApprovalStopsOnlyOriginalDownload() async throws {
        let fixture = try Fixture(apple: true)
        fixture.dispatchedRemotely = true
        fixture.languageStatus = "supported"
        let session = await fixture.session()
        session.choose(.apple)
        session.draft.source = "en"
        session.checkLanguages()
        try await waitFor { !session.busy }
        session.checkLanguages(download: true)
        try await waitFor { session.waiting != nil }
        let review = try #require(session.waiting)
        session.close()
        try await waitFor { !session.busy }
        let requests = fixture.replies.suffix(2)
        #expect(requests.first?["allow"] == .bool(false))
        #expect(requests.last?["appleOperation"] == .string("download") && requests.last?["cancel"] == .bool(true))
        #expect(requests.allSatisfy { $0["approval"] == review["approval"] })
        #expect(session.message == nil && session.draft.text.isEmpty && session.result == nil)
    }

    @Test func appleOnlyGrantDoesNotRequireAModelOrFollowANewGrant() async throws {
        let fixture = try Fixture(apple: true)
        let appleOnly = fixture.connector.items("operations").filter { $0["execution"]?.text("capability") == "apple" }
        fixture.connector = fixture.connector.updating("operations", .array(appleOnly))
        let session = await fixture.session()
        fixture.app.models = []
        #expect(fixture.client.usesTranslation(fixture.binding) && session.allowsText && !session.allowsDocument)
        session.choose(.apple)
        session.draft.source = "en"
        session.checkLanguages()
        try await waitFor { !session.busy }
        #expect(session.input != nil)
        fixture.appleActions = []
        await fixture.client.refresh(force: true)
        #expect(!session.current)
        session.translate()
        #expect(!session.busy && fixture.replies.count == 1)
    }
}
