import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AnalyticsNativeSessionTests {
    typealias J = ComponentJSON

    @MainActor final class Host {
        let area = UUID(), account = UUID().uuidString, workspace = UUID().uuidString
        let source: AnalyticsNativeSource
        let page: ComponentPage
        let definition: J
        let id: String
        var online = true, duringRead: (() -> Void)?
        var grants: [String]
        var review = false
        var requests = [J]()
        var answer: J

        init(_ source: AnalyticsNativeSource, language: String = "en") throws {
            let env = ProcessInfo.processInfo.environment
            let root = try #require(env["AIDES_TEST_ANALYTICS_VIEW"])
            let dir = env["AIDES_TEST_ANALYTICS_COPY"] ?? root + "/locales"
            let ops = env["AIDES_TEST_ANALYTICS_CONNECTORS"] ?? root + "/connector"
            func load(_ name: String) throws -> J {
                try JSONDecoder().decode(J.self,from:Data(contentsOf:URL(fileURLWithPath:name+".json")))
            }
            let tables = try ["en":load(dir+"/en"),"zh-Hans":load(dir+"/zh-Hans")]
            page = try ComponentPage(load(root+"/views/"+source.rawValue),tables:tables,preferences:[language])
            definition = try load(ops+"/"+source.rawValue)
            self.source = source
            grants = source.operations.sorted()
            answer = AnalyticsNativeTests().receipt(source)
            id = answer.text("resource")
        }

        var view: J {
            .object(["id":.string("v"),"kind":.string("view"),"entry":.string(source.rawValue),
                     "area":.string(area.uuidString),"enabled":.bool(true),"installation":.string("app"),
                     "version":.number(1),"connector":.string("c"),"connectorVersion":.number(2)])
        }

        var catalog: J {
            let name = source.rawValue
            let display = J.array([.string("display")])
            let purposes = Dictionary(uniqueKeysWithValues:source.operations.map { ($0,display) })
            let operations = J.array(grants.map(J.string))
            let row = J.object(["id":.string(account),"installation":.string("app"),"entry":.string(name),"name":.string("Example"),
                "declaration":.string(name),"origin":.string(source.origin),"method":.string("oauth"),"serviceOperations":operations])
            let entry = J.object(["id":.string(name),"requires":.array([.string("connector:"+name)])])
            let item = J.object(["id":.string("app"),"generation":.string("g"),
                "manifest":.object(["id":.string("website-analytics"),"views":.array([entry])]),
                "connectors":.object([name:definition.updating("purposeUses",.object(purposes))])])
            let roots = J.array([.string(id),.string(source == .ga4 ? "2/3" : "sc-domain:example.org")])
            let link = view.updating("kind",.string("connector")).updating("id",.string("c")).updating("version",.number(2))
                .updating("operations",operations).updating("connection",.string(account))
                .updating("resources",roots).updating("resourcePurposes",.object([id:display]))
            return .object(["workspaceID":.string(workspace),"revision":.number(1),"connections":.array([row]),
                            "installations":.array([item]),"bindings":.array([view,link])])
        }

        lazy var client = ComponentClient(area:area) { [unowned self] payload in
            let request = J.object(payload)
            if request.text("action") == "catalog" { return self.catalog }
            self.requests.append(request)
            self.duringRead?()
            if self.review, request.text("action") == "invoke" {
                return .object(["status":.string("waiting"),"summary":.string("Review"),"pickup":.bool(true),
                                "approval":request["requestID"]!])
            }
            if request["allow"] == .bool(false) { return .object(["status":.string("denied")]) }
            return .object(["status":.string("ok"),"data":self.answer])
        }

        func start(_ location: J? = nil) async throws -> AnalyticsNativeSession {
            await client.refresh(force:true)
            return try #require(AnalyticsNativeSession(client:client,binding:view,page:page,location:location,
                                                       connected:{ self.online }))
        }
    }

    func settle(_ session: AnalyticsNativeSession) async throws {
        let until = ContinuousClock.now.advanced(by:.seconds(2))
        while session.busy, ContinuousClock.now < until { await Task.yield() }
        try #require(!session.busy)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_ANALYTICS_VIEW"] != nil),
          arguments:[AnalyticsNativeSource.ga4,.searchconsole])
    func widgetPrefillNeverRunsAReport(_ source: AnalyticsNativeSource) async throws {
        let host = try Host(source)
        let fields = AnalyticsNativeTests().fields(source)
        let session = try await host.start(fields)
        #expect(session.access.resources == [host.id] && session.fields == fields)
        #expect(session.access.accountID == host.account)
        #expect(!session.access.accountLabel.contains(host.account))
        #expect(host.requests.isEmpty)
        session.read("report")
        session.read("report")
        try await settle(session)
        #expect(host.requests.count == 1 && session.receipt?.value == host.answer)
        #expect(host.requests[0]["input"]?["resource"] == .string(host.id))
        session.set("days",to:"14")
        #expect(session.receipt == nil && host.requests.count == 1)
        session.set("resource",to:"")
        session.read("report")
        #expect(host.requests.count == 1)
        host.client.invalidate()
        #expect(!session.current)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_ANALYTICS_VIEW"] != nil))
    func directoryOnlyAndLateReplies() async throws {
        let host = try Host(.searchconsole)
        host.grants = ["sites"]
        let session = try await host.start(AnalyticsNativeTests().fields(.searchconsole))
        #expect(session.fields == AnalyticsNativeSource.searchconsole.defaults)
        session.set("resource",to:host.id)
        session.read("report")
        session.read("details")
        #expect(host.requests.isEmpty && !session.busy)
        host.answer = .object(["source":.string("searchconsole"),"page":.number(1),"items":.array([]),
                               "status":.string("empty"),"fetched":.string("2026-03-18T12:00:00Z")])
        session.read("sites")
        try await settle(session)
        #expect(session.receipt?.status == "empty")
        host.duringRead = { [weak host] in host?.online = false }
        session.read("sites")
        try await settle(session)
        #expect(session.receipt == nil && !session.current && session.fields.text("resource").isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_ANALYTICS_VIEW"] != nil))
    func approvalAndPagingKeepTheOriginalWindow() async throws {
        let host = try Host(.ga4)
        let session = try await host.start()
        host.review = true
        host.answer = host.answer.updating("fetched",.string("2026-03-12T18:00:00Z"))
        session.set("resource",to:host.id)
        session.read("report")
        try await settle(session)
        let first = try #require(session.pending)
        session.decide(first,allow:false)
        try await settle(session)
        #expect(session.problem == "denied" && session.receipt == nil)
        let row = J.object(["date":.string("2026-03-05"),"sourceMedium":.string("google / organic")])
        host.answer = host.answer.updating("items",.array([row])).updating("next",.number(2))
        session.read("report")
        try await settle(session)
        let review = try #require(session.pending)
        await session.pickup(review,interval:.zero)
        try await settle(session)
        #expect(session.receipt?.next == 2)
        host.review = false
        host.answer = host.answer.updating("page",.number(2)).updating("next",nil)
        session.turn(3)
        #expect(!session.busy)
        session.turn(2)
        try await settle(session)
        #expect(session.receipt?.page == 2)
        #expect(host.requests.last?["input"]?["endDate"] == .string("2026-03-11"))
    }
}
