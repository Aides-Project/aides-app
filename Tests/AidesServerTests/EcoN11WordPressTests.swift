import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor WPFixture {
    static let base = "https://journal.example/team"
    static let site = WordPressClient.Identity(site:base,zone:"America/New_York",publish:true,upload:true)
    static let sample: CJ = .object([
        "id":.int(42),"author":.int(7),"status":.string("draft"),"title":.object(["raw":.string("Trip")]),
        "content":.object(["raw":.string("Day one")]),"password":.string(""),"excerpt":.object(["raw":.string("")]),
        "format":.string("standard"),"template":.string(""),"slug":.string("trip"),
        "categories":.array([.int(8)]),"tags":.array([]),"featured_media":.int(0),
        "modified_gmt":.string("2026-09-10T13:00:00"),"date":.string("2026-09-10T09:00:00"),
        "date_gmt":.string("2026-09-10T13:00:00"),"link":.string(base + "/?p=42")
    ])
    var row = sample
    var attempts = 0
    var failAfterWrite = false

    static func reply(_ value: CJ, _ status: Int = 200) throws -> ServiceResponse {
        .init(status:status,headers:["x-wp-totalpages":"1"],body:try JSONEncoder().encode(value))
    }

    nonisolated func client(site: String = base, user: String = "7") throws -> WordPressClient {
        WordPressClient(endpoint:try .init(bound:Self.base,privateNetwork:false),username:"editor",user:user,
            discover: {
                try Self.reply(.object(["home":.string(site),"url":.string(site),
                    "timezone_string":.string("America/New_York"),"namespaces":.array([.string("wp/v2")])]))
            },send: { command,path,query in try await self.exchange(command,path,query) })
    }

    func replace(_ raw: String) {
        var value = row.objectValue ?? [:]
        value["content"] = .object(["raw":.string(raw)])
        row = .object(value)
    }

    func disconnect() { failAfterWrite = true }

    func exchange(_ command: ServiceCommand, _ path: [String], _ query: [URLQueryItem]) throws -> ServiceResponse {
        #expect(path.starts(with:["wp-json","wp","v2"]))
        let key = path.dropFirst(3).joined(separator:"/")
        let params = Dictionary(uniqueKeysWithValues:query.map { ($0.name,$0.value ?? "") })
        switch command {
        case .get:
            #expect(params["context"] == "edit")
            switch key {
            case "users/me":
                return try Self.reply(.object(["id":.int(7),"username":.string("editor"),
                    "capabilities":.object(["edit_posts":.bool(true),"publish_posts":.bool(true),"upload_files":.bool(true)])]))
            case "posts/42": return try Self.reply(row)
            case "posts":
                #expect(params["author"] == "7")
                #expect(params["page"] == "1")
                #expect(params["categories"] == "8")
                #expect(params["status"] == "draft")
                return try Self.reply(.array([row]))
            case "media/31": return try Self.reply(.object(["id":.int(31),"author":.int(7),"mime_type":.string("image/png"),
                                                          "media_type":.string("image"),"alt_text":.string("Poster")]))
            default: throw ComponentAdapterError.invalid
            }
        case .wordpressUpload(let name,let mime,_,let alt):
            #expect(key == "media")
            #expect(name == "poster.png" && mime == "image/png" && alt == "Poster")
            attempts += 1
            return try Self.reply(.object(["id":.int(31)]),201)
        case .post(let payload):
            attempts += 1
            guard ["posts","posts/42"].contains(key), let status = payload["status"] else { throw ComponentAdapterError.invalid }
            var value = row.objectValue ?? [:]
            if key == "posts" {
                #expect(status == .string("draft"))
                #expect(payload["author"] == .int(7))
                #expect(payload["content"] == .string("Day one"))
            }
            for field in ["status","date_gmt","featured_media","tags","categories"] {
                if let item = payload[field] { value[field] = item }
            }
            if let body = payload["content"] { value["content"] = .object(["raw":body]) }
            row = .object(value)
            if failAfterWrite { throw ServiceTransportError.timeout }
            return try Self.reply(.object(["id":.int(42),"status":status]),key == "posts" ? 201 : 200)
        default: throw ComponentAdapterError.denied
        }
    }
}

struct EcoN11WordPressTests {
    private func selection(_ client: WordPressClient) async throws -> [String:CJ] {
        let post = try await client.post("42")
        var fields = post.values
        fields["id"] = .string("42")
        fields["version"] = .string(post.version)
        fields["zone"] = .string(WPFixture.site.zone)
        return fields
    }

    @Test func draftAndSeparateHumanPublication() async throws {
        let fixture = WPFixture()
        let client = try fixture.client()
        let site = try await client.identity()
        let draft = try await client.write("create",input:.object(["title":.string("Trip"),"body":.string("Day one")]),site:site)
        #expect(draft["status"] == .string("draft"))
        var input = try await selection(client)
        let compare = try await client.write("compare",input:.object(input),site:site)
        #expect(compare["saved"] == .bool(true))
        input["checked"] = compare["checked"]
        let result = try await client.write("publish",input:.object(input),site:site)
        #expect(result["status"] == .string("publish"))
        #expect(result["link"] == .string(WPFixture.base + "/?p=42"))
        #expect(await fixture.attempts == 2)
        #expect(EcoN11.routes.filter { $0.callers.contains("agent") }.map(\.operation) == ["create"])
        #expect(EcoN11.routes.filter { $0.callers.contains("widget") }.map(\.operation) == ["queue"])
    }

    @Test func identityFilterAndConcurrentChange() async throws {
        let fixture = WPFixture()
        let client = try fixture.client()
        await #expect(throws: ComponentAdapterError.denied) { try await fixture.client(site:"https://journal.example/other").identity() }
        await #expect(throws: ComponentAdapterError.denied) { try await fixture.client(user:"8").identity() }
        let page = try await client.posts(.object(["status":.string("draft"),"category":.string("8"),"page":.string("1")]),
                                          site:WPFixture.site,widget:false)
        #expect(page["items"]?.list.first?["editable"] == .bool(true))
        var input = try await selection(client)
        input["checked"] = input["version"]
        await fixture.replace("Remote edit")
        let compare = try await client.write("compare",input:.object(input),site:WPFixture.site)
        #expect(compare["conflict"] == .bool(true))
        #expect(compare["remote"]?.text.contains("Remote edit") == true)
        #expect(compare["local"]?.text.contains("Day one") == true)
        await #expect(throws: ComponentAdapterError.conflict) {
            try await client.write("edit",input:.object(input),site:WPFixture.site)
        }
        await fixture.replace("<!-- wp:custom --><script>bad()</script>")
        let block = try await client.post("42")
        #expect(!block.editable)
        #expect(await fixture.attempts == 0)
    }

    @Test func offsetGapAndScheduledReceipt() async throws {
        let now = Date(timeIntervalSince1970:0)
        let zone = "America/New_York"
        #expect(throws: ComponentAdapterError.invalid) {
            try WordPressDraft.schedule("2027-03-14T02:30:00-05:00",zone:zone,now:now)
        }
        #expect(try WordPressDraft.schedule("2027-11-07T01:30:00-04:00",zone:zone,now:now) == "2027-11-07T05:30:00")
        #expect(try WordPressDraft.schedule("2027-11-07T01:30:00-05:00",zone:zone,now:now) == "2027-11-07T06:30:00")
        let fixture = WPFixture()
        let client = try fixture.client()
        var input = try await selection(client)
        input["checked"] = input["version"]
        input["when"] = .string("2027-11-07T01:30:00-05:00")
        let result = try await client.write("schedule",input:.object(input),site:WPFixture.site,now:now)
        #expect(result["status"] == .string("future"))
    }

    @Test func uploadedImageSurvivesDeniedPublishAndLostReply() async throws {
        let fixture = WPFixture()
        let client = try fixture.client()
        let media = try await client.upload(image:.init(name:"poster.png",mime:"image/png",data:Data([1]),alt:"Poster"),site:WPFixture.site)
        var input = try await selection(client)
        input["checked"] = input["version"]
        let contributor = WordPressClient.Identity(site:WPFixture.base,zone:WPFixture.site.zone,publish:false,upload:false)
        await #expect(throws: ComponentAdapterError.denied) {
            try await client.write("publish",input:.object(input),site:contributor)
        }
        await fixture.disconnect()
        await #expect(throws: ServiceTransportError.timeout) {
            try await client.write("submit",input:.object(input),site:contributor)
        }
        #expect(media["id"] == .string("31"))
        #expect(await fixture.attempts == 2)
        let checked = try await client.post("42")
        #expect(checked.status == "pending")
    }

    @Test func malformedAndRevokedResponses() throws {
        for status in [401,403,429,500,503] {
            #expect(throws: (any Error).self) {
                try WordPressClient.decode(.init(status:status,headers:[:],body:Data()))
            }
        }
        #expect(throws: ComponentAdapterError.invalid) {
            try WordPressClient.decode(.init(status:200,headers:[:],body:Data(#"{"id":1,"id":2}"#.utf8)))
        }
        #expect(throws: ComponentAdapterError.invalid) {
            try WordPressDraft(.object(["title":.string("Hello"),"body":.string("[embed]text")]))
        }
    }
}
