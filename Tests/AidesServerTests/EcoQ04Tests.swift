import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// The test providers never share a session. The only handoff is a selected,
/// independently validated local PNG. No service registration is installed.
private actor Q04Studio {
    static let site = "https://studio.example/news"
    static let png = "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAGCAIAAABrW6giAAAAFklEQVR4nGMQyroERwx3ZmXAEQMZMgCdmSYRbsQOnwAAAABJRU5ErkJggg=="
    var exports = 0
    var changes: [String] = []
    var status = ""
    var allowUpload = false
    func selectUpload() { allowUpload = true }

    func tool(_ tool: CanvaTool, _ args: [String:CJ]) throws -> CJ {
        let result: String
        switch tool {
        case .folder:
            #expect(args["folder_id"] == .string("chosen"))
            result = #"{"items":[{"type":"design","design":{"id":"D0000000404","title":"Festival"}}]}"#
        case .design:
            result = #"{"design":{"id":"D0000000404","title":"Festival","owner":{"team_id":"red","user_id":"artist"},"page_count":2,"updated_at":9,"urls":{"edit_url":"https://www.canva.com/d/edit"}}}"#
        case .formats: result = #"{"formats":{"png":{"page_numbers":[2]}}}"#
        case .export:
            #expect(args == ["design_id":.string("D0000000404"),"pages":.array([.int(2)]),"format":.string("png")])
            exports += 1
            result = #"{"job":{"status":"success","urls":["https://export-download.canva.com/temporary"]}}"#
        default: throw ComponentAdapterError.denied
        }
        return try CanvaAPI.decode(.object(["content":.array([.object(["type":.string("text"),"text":.string(result)])])]))
    }

    nonisolated func siteClient() throws -> WordPressClient {
        WordPressClient(endpoint:try .init(bound:Self.site,privateNetwork:false),username:"writer",user:"18",discover:{
            Self.reply(#"{"home":"https://studio.example/news","url":"https://studio.example/news","timezone_string":"Asia/Tokyo","namespaces":["wp/v2"]}"#)
        }, send:{ try await self.request($0,$1,$2) })
    }

    static func reply(_ json: String, status: Int = 200) -> ServiceResponse {
        .init(status:status,headers:["x-wp-totalpages":"1"],body:Data(json.utf8))
    }

    func request(_ command: ServiceCommand, _ path: [String], _ params: [URLQueryItem]) throws -> ServiceResponse {
        #expect(path.starts(with:["wp-json","wp","v2"]))
        let key = path.dropFirst(3).joined(separator:"/")
        switch (key,command) {
        case ("users/me",.get):
            let upload = allowUpload ? "true" : "false"
            return Self.reply(#"{"id":18,"username":"writer","capabilities":{"edit_posts":true,"publish_posts":true,"upload_files":\#(upload)}}"#)
        case ("media",.wordpressUpload(let name,let mime,let bytes,let alt)):
            #expect(allowUpload)
            #expect(name == "Canva-D0000000404-p2.png" && mime == "image/png")
            #expect(bytes.base64EncodedString() == Self.png)
            #expect(alt == "Festival")
            let plan = try command.prepare(on:.init(bound:Self.site,privateNetwork:false),
                                           path:path,action:"create",headers:[:],profile:"wordpress")
            let form = try #require(plan.body)
            #expect(form.range(of:bytes) != nil)
            #expect(form.range(of:Data("canva.com".utf8)) == nil)
            changes.append("upload")
            return Self.reply(#"{"id":321}"#,status:201)
        case ("media/321",.get):
            return Self.reply(#"{"id":321,"author":18,"media_type":"image","mime_type":"image/png","alt_text":"Festival"}"#)
        case ("posts",.post(let draft)):
            #expect(draft == .object(["author":.int(18),"status":.string("draft"),"title":.string("Festival"),
                                     "content":.string("Doors at six"),"tags":.array([]),"featured_media":.int(321)]))
            status = "draft"
            changes.append(status)
            return Self.reply(#"{"id":23,"status":"draft"}"#,status:201)
        case ("posts/23",.get):
            guard !status.isEmpty else { throw ComponentAdapterError.invalid }
            return Self.reply(#"{"id":23,"author":18,"status":"\#(status)","title":{"raw":"Festival"},"content":{"raw":"Doors at six"},"password":"","excerpt":{"raw":""},"format":"standard","template":"","slug":"festival","categories":[5],"tags":[],"featured_media":321,"modified_gmt":"2026-08-01T02:11:10","date":"2026-08-01T11:11:10","date_gmt":"2026-08-01T02:11:10","link":"https://studio.example/news/?p=23"}"#)
        case ("posts/23",.post(let publish)):
            #expect(status == "draft" && publish["status"] == .string("publish"))
            #expect(publish.objectValue?.count == 2 && publish["date_gmt"] != nil)
            status = "publish"
            changes.append(status)
            throw ServiceTransportError.timeout // Accepted remotely, acknowledgement lost.
        case ("posts",.get):
            #expect(params.contains(.init(name:"status",value:"pending,future")))
            return Self.reply("[]")
        default: throw ComponentAdapterError.denied
        }
    }
}

struct EcoQ04Tests {
    @Test func selectedFileOnlyThenSeparatePreviewAndPublication() async throws {
        let studio = Q04Studio(), desk = CanvaDesk()
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let file = root.appending(path:"Canva-D0000000404-p2.png")
        let bytes = try #require(Data(base64Encoded:Q04Studio.png))
        let api = try CanvaAPI(scope:CanvaScope("red/chosen/none",subject:"red:artist"),
            exchange:{ try await studio.tool($0,$1) },deliver:{ ticket, format in
                #expect(ticket == "https://export-download.canva.com/temporary")
                try CanvaExport.validate(.init(status:200,headers:["content-type":"image/png"],body:bytes),format:format)
                try bytes.write(to:file,options:.withoutOverwriting)
                return .object(["items":.array([.object(["status":.string("ok")])])])
            })
        func run(_ op: String, _ args: [String:CJ]) async throws -> CJ {
            try await desk.run("area-a",subject:"red:artist",operation:op,input:.object(args),api:api)
        }
        let found = try await run("search",["query":.string("Festival"),"batch":.int(1)])
        let id = try #require(found["items"]?.list.first?["id"])
        let offered = try await run("formats",["id":id,"page":.int(2)])
        #expect(offered["png"] == .bool(true))
        let version = try #require(offered["version"])
        let request: [String:CJ] = ["id":id,"page":.int(2),"version":version,"format":.string("png"),"directory":.string("chosen")]
        let result = try await run("export",request)
        #expect(!String(describing:result).contains("temporary"))
        await #expect(throws:ComponentAdapterError.conflict) { try await run("export",request) }
        #expect(await studio.exports == 1)
        let widget = await desk.status("area-a")
        #expect(widget["items"]?.list.first?["status"] == .string("exported"))
        let inactive = await desk.status("area-b")
        #expect(inactive["items"] == .array([]))

        let client = try studio.siteClient()
        let media = try WordPressMedia(name:file.lastPathComponent,mime:"image/png",data:Data(contentsOf:file),alt:"Festival")
        let denied = try await client.identity()
        await #expect(throws:ComponentAdapterError.denied) { try await client.upload(image:media,site:denied) }
        #expect(await studio.changes.isEmpty)
        #expect(try Data(contentsOf:file) == bytes)
        await studio.selectUpload()
        let site = try await client.identity()
        let receipt = try await client.upload(image:media,site:site)
        #expect(receipt["site"] == .string(Q04Studio.site))
        #expect(receipt["digest"] == .string(ComponentAdapterHost.digest(bytes)))
        let feature = try #require(receipt["id"])
        let saved = try await client.write("create",input:.object(["title":.string("Festival"),
            "body":.string("Doors at six"),"image":feature]),site:site)
        #expect(saved["status"] == .string("draft"))
        let post = try await client.post("23")
        var fields = post.values
        fields["version"] = saved["version"]
        fields["id"] = saved["id"]
        fields["zone"] = saved["zone"]
        let unchecked = CJ.object(fields)
        await #expect(throws:ComponentAdapterError.conflict) { try await client.write("publish",input:unchecked,site:site) }
        let preview = try await client.write("compare",input:unchecked,site:site)
        #expect(preview["saved"] == .bool(true) && preview["conflict"] == .bool(false))
        #expect(await studio.changes == ["upload","draft"])
        fields["checked"] = preview["checked"]
        let checked = CJ.object(fields)
        await #expect(throws:ServiceTransportError.timeout) { try await client.write("publish",input:checked,site:site) }

        let reconnected = try studio.siteClient()
        let live = try await reconnected.identity()
        let after = try await reconnected.post("23")
        #expect(after.status == "publish" && after.link == Q04Studio.site + "/?p=23")
        #expect(after.image == 321 && !after.editable)
        await #expect(throws:ComponentAdapterError.conflict) { try await reconnected.write("publish",input:checked,site:live) }
        let queue = try await reconnected.posts(.object([:]),site:live,widget:true)
        #expect(queue["items"] == .array([]))
        #expect(await studio.changes == ["upload","draft","publish"])
        #expect(try Data(contentsOf:file) == bytes)
    }
}
