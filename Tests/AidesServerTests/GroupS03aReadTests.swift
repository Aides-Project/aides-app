import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension AsanaFixture {
    static let timestamp = "2026-12-20T18:00:00.000Z"
    static let now = Date(timeIntervalSince1970:1_798_000_000)
    static func ref(_ id: String) -> CJ { .object(["gid":.string(id)]) }
    static let identity = CJ.object(["gid":.string("42"),"workspaces":.array([ref("11")])])
    static let info = CJ.object(["gid":.string("22"),"name":.string("Release"),"workspace":ref("11"),
                                 "archived":.bool(false),"modified_at":.string(timestamp)])
    static let section = CJ.object(["gid":.string("33"),"name":.string("Ready"),"project":ref("22")])
    static func membership(_ project: String, _ section: String) -> CJ {
        .object(["project":ref(project),"section":.object(["gid":.string(section),"name":.string("Ready")])])
    }
    static func task(_ id: String = "55", _ changes: [String:CJ] = [:]) -> CJ {
        var values: [String:CJ] = [
            "gid":.string(id),"workspace":ref("11"),"name":.string("Release"),"assignee":ref("42"),
            "memberships":.array([membership("22","32"),membership("23","34")]),"num_subtasks":.int(2),
            "due_on":.string("2026-12-23"),"due_at":.null,"modified_at":.string(timestamp),
            "completed":.bool(false),"parent":.null,"email":.string("do not project")
        ]
        values.merge(changes) { _, new in new }
        return .object(values)
    }
    static func page(_ items: [CJ], next: String? = nil) -> CJ {
        .object(["data":.array(items),"next_page":next.map {
            .object(["offset":.string($0),"uri":.string("https://example.invalid")])
        } ?? .null])
    }

    static func read(_ op: String, _ fields: [String:String] = [:], caller: String = "view",
                     fetch: @escaping @Sendable ([String],[URLQueryItem]) throws -> CJ) throws -> AsanaAPI {
        let route = try scope(op,fields,caller:caller)
        return AsanaAPI(scope:route,now:now) { command,path,query in
            guard case .get = command else { throw ComponentAdapterError.denied }
            if path == ["users","me"] { return .object(["data":identity]) }
            if path == ["projects","22"] { return .object(["data":info]) }
            return try fetch(path,query)
        }
    }
}

struct GroupS03aReadTests {
    typealias F = AsanaFixture

    @Test func membershipsAndProgress() async throws {
        let api = try F.read("tasks",["period":"mine","section":"32","member":"42"]) { path,query in
            #expect(path == ["projects","22","tasks"])
            #expect(!query.contains { $0.value?.contains("example.invalid") == true })
            if query.contains(.init(name:"offset",value:"opaque+token=")) {
                return F.page([F.task(),F.task("56",["completed":.bool(true)]),F.task("57")])
            }
            return F.page([F.task()],next:"opaque+token=")
        }
        let result = try await api.read()
        #expect(result["total"] == .int(3) && result["completed"] == .int(1))
        let rows = try #require(result["items"]?.list)
        #expect(rows.count == 2)
        #expect(rows.first?["shared"] == .bool(true))
        #expect(rows.first?["section"] == .string("32"))
        #expect(rows.first?["memberships"] == nil && rows.first?["email"] == nil)
        #expect(rows.first?["link"] == .string("https://app.asana.com/0/22/55"))
    }

    @Test func datesAndWidget() async throws {
        let api = try F.read("tasks",["period":"upcoming","through":"2026-12-22","zone":"America/Los_Angeles"],
                             caller:"widget") { _,_ in
            F.page([F.task(),F.task("56",["due_at":.string("2026-12-23T02:00:00Z")]),
                    F.task("57",["due_on":.null]),F.task("58",["completed":.bool(true)])])
        }
        let result = try await api.read()
        let rows = try #require(result["items"]?.list)
        #expect(rows.count == 1 && rows.first?["id"] == .string("56"))
        #expect(rows.first?["dueKind"] == .string("time"))
        #expect(rows.first?["version"] == nil && rows.first?["member"] == nil)
        #expect(try AsanaDate.deadline(.object([:])).kind == "hidden")
        #expect(try AsanaDate.deadline(.object(["due_at":.null,"due_on":.null])).kind == "none")
        #expect(!AsanaDate.valid("2026-02-29"))
        #expect(AsanaDate.instant("2026-12-31T24:15:00Z") == nil)
        #expect(AsanaDate.instant("2026-12-31T00:15:00+08:00") != nil)
    }

    @Test func rejectMismatchedGrantsAndPagination() async throws {
        let loop = try F.read("tasks") { _,_ in F.page([],next:"cycle") }
        await #expect(throws: ServiceTransportError.pagination) { try await loop.read() }
        let foreign = try F.read("tasks") { _,_ in F.page([F.task("55",["memberships":.array([])])]) }
        await #expect(throws: ComponentAdapterError.denied) { try await foreign.read() }
        let mistaken = try F.read("detail",["id":"55"]) { _,_ in .object(["data":F.task("56")]) }
        await #expect(throws: ComponentAdapterError.denied) { try await mistaken.read() }
        let missing = try F.read("tasks") { _,_ in F.page([]) }
        let result = try await missing.read()
        #expect(result["status"] == .string("empty"))
        let moved = try F.read("sections") { _,_ in F.page([.object(["gid":.string("33"),"project":F.ref("23")])]) }
        await #expect(throws: ComponentAdapterError.denied) { try await moved.read() }
    }

    @Test func scopedChildrenAndComments() async throws {
        for op in ["comments","subtasks"] {
            let detail = try F.read(op,["id":"55"]) { path,_ in
                if path == ["tasks","55"] { return .object(["data":F.task()]) }
                if path.last == "stories" {
                    return F.page([.object(["gid":.string("72"),"resource_subtype":.string("comment_added"),
                        "target":F.ref("55"),"text":.string("Hello"),"created_at":.string(F.timestamp)])])
                }
                return F.page([F.task("56",["memberships":.array([]),"parent":F.ref("55")])])
            }
            let rows = try #require(try await detail.read()["items"]?.list)
            #expect(rows.first?["title"] == .string(op == "comments" ? "Hello" : "Release"))
            #expect(rows.first?["version"] == nil)
        }
    }
}

extension GroupS03aReadTests {
    private func combined(_ also: String, allowed: Bool = true) throws -> AsanaScope {
        let second = "asana.11.23"
        let purposes: CJ = .object([F.resource:.array([.string("display")]),
            second:.array(allowed ? [.string("display")] : [])])
        return try AsanaScope("tasks",input:.object(["resource":.string(F.resource),"also":.string(also)]),
            selector:F.resource,settings:.object(["resources":.array([.string(F.resource),.string(second)]),
                                                 "resourcePurposes":purposes]),
            caller:"view",scopes:AsanaScope.reading,subject:"42",binding:"first")
    }

    @Test func explicitMultiProjectDeduplication() async throws {
        for also in ["22","23,23","24","23,24,25","asana.12.23"] {
            #expect(throws:ComponentAdapterError.self) { try combined(also) }
        }
        #expect(throws:ComponentAdapterError.denied) { try combined("23",allowed:false) }
        #expect(throws:ComponentAdapterError.denied) {
            try F.scope("complete",["id":"55","also":"23","version":String(repeating:"d",count:64),"previous":"Release"])
        }
        let selected = try combined("23")
        let api = AsanaAPI(scope:selected,now:F.now) { command,path,_ in
            guard case .get = command else { throw ComponentAdapterError.denied }
            switch path {
            case ["users","me"]: return .object(["data":F.identity])
            case ["projects","22"]: return .object(["data":F.info])
            case ["projects","23"]:
                var info = F.info.objectValue ?? [:]
                info["gid"] = .string("23")
                info["name"] = .string("Beta")
                return .object(["data":.object(info)])
            case ["projects","22","tasks"]: return F.page([F.task()])
            case ["projects","23","tasks"]:
                return F.page([F.task(),F.task("56",["completed":.bool(true),
                                                      "memberships":.array([F.membership("23","34")])])])
            default: throw ComponentAdapterError.invalid
            }
        }
        let value = try await api.read()
        let rows = try #require(value["items"]?.list)
        #expect(rows.count == 2 && value["total"] == .int(2) && value["completed"] == .int(1))
        #expect(value["projectVersion"] == nil)
        #expect(rows.first?["id"] == .string("55") && rows.first?["projectResource"] == .string(F.resource))
        #expect(rows.last?["id"] == .string("56") && rows.last?["projectResource"] == .string("asana.11.23"))
        #expect(rows.last?["projectName"] == .string("Beta"))
    }
}
