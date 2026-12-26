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
        .init(status:status,headers:["x-wp-totalpages":json == "[]" ? "0" : "1"],body:Data(json.utf8))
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
    private func contract(_ ops: [String:CJ], _ key: String, _ input: CJ, _ output: CJ? = nil) throws {
        guard !ops.isEmpty else { return }
        let op = try #require(ops[key])
        try ComponentSchema.check(input, #require(op["input"]))
        if let output { try ComponentSchema.check(output, #require(op["output"]), strict:false) }
    }

    @Test func selectedFileOnlyThenSeparatePreviewAndPublication() async throws { try await publishStory([:]) }

    private func publishStory(_ ops: [String:CJ]) async throws {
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
                let item = CJ.object(["index":.int(0),"status":.string("ok"),"name":.string(file.lastPathComponent),
                                      "digest":.string(ComponentAdapterHost.digest(bytes))])
                return .object(["receipt":.string("synthetic"),"items":.array([item])])
            })
        func run(_ op: String, _ args: [String:CJ]) async throws -> CJ {
            let response = try await desk.run("area-a",subject:"red:artist",operation:op,input:.object(args),api:api)
            try contract(ops,"canva." + op,.object(args),response)
            return response
        }
        let found = try await run("search",["query":.string("Festival"),"batch":.int(1)])
        let id = try #require(found["items"]?.list.first?["id"])
        let offered = try await run("formats",["id":id,"page":.int(2)])
        #expect(offered["png"] == .bool(true))
        let version = try #require(offered["version"])
        let request: [String:CJ] = ["id":id,"page":.int(2),"version":version,"format":.string("png"),"directory":.string(String(repeating:"a",count:64))]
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
        let upload = CJ.object(["resource":.string("18"),"handle":.string(String(repeating:"b",count:64)),
            "name":.string(media.name),"digest":.string(ComponentAdapterHost.digest(bytes)),"alt":.string(media.alt)])
        try contract(ops,"wordpress.upload",upload,receipt)
        let feature = try #require(receipt["id"])
        let create = CJ.object(["resource":.string("18"),"title":.string("Festival"),
            "body":.string("Doors at six"),"image":feature])
        let saved = try await client.write("create",input:create,site:site)
        try contract(ops,"wordpress.create",create,saved)
        #expect(saved["status"] == .string("draft"))
        let post = try await client.post("23")
        var fields = post.values
        fields["resource"] = .string("18")
        fields["version"] = saved["version"]
        fields["id"] = saved["id"]
        fields["zone"] = saved["zone"]
        let unchecked = CJ.object(fields)
        await #expect(throws:ComponentAdapterError.conflict) { try await client.write("publish",input:unchecked,site:site) }
        let preview = try await client.write("compare",input:unchecked,site:site)
        try contract(ops,"wordpress.compare",unchecked,preview)
        #expect(preview["saved"] == .bool(true) && preview["conflict"] == .bool(false))
        #expect(await studio.changes == ["upload","draft"])
        fields["checked"] = preview["checked"]
        let publish = try #require(EcoN11.routes.first { $0.operation == "publish" })
        #expect(Set(fields.keys) == publish.inputs)
        let checked = CJ.object(fields)
        try contract(ops,"wordpress.publish",checked)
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

/// Different accounts, same visible title, two independent remote stores.
/// Both drop the first acknowledgement AFTER applying the edit.
private actor Q04Lists {
    static let channel = "UC0000000000000000000001"
    static let subject = "q04-trakt-viewer-001"
    static let film = #"{"ids":{"trakt":78},"title":"Festival","year":2021,"runtime":95}"#
    var videoWrites = 0
    var filmWrites = 0

    nonisolated func video(_ operation: String, _ input: CJ, owner: String = channel) async throws -> CJ {
        let api = YouTubeLibrary(owner:owner,input:input) { method,path,fields,headers in
            #expect(headers.isEmpty)
            return try await self.youtube(method,path,fields)
        }
        return try await api.perform(operation)
    }

    private func youtube(_ method: ServiceCommand, _ path: String, _ fields: [String:String]) throws -> ServiceResponse {
        let rows: String
        switch (method,path) {
        case (.get,"channels"):
            #expect(fields == ["mine":"true","part":"id"])
            rows = #"{"id":"\#(Self.channel)"}"#
        case (.get,"playlists"):
            #expect(fields["id"] == "PLprivate")
            rows = #"{"id":"PLprivate","etag":"r3","snippet":{"title":"Festival","channelId":"\#(Self.channel)","publishedAt":"2026-12-01T17:00:00Z"},"status":{"privacyStatus":"private"}}"#
        case (.get,"videos"):
            #expect(fields["id"] == "film0000078")
            rows = #"{"id":"film0000078","etag":"f1","snippet":{"title":"Festival","channelTitle":"Studio"},"status":{"privacyStatus":"public","uploadStatus":"processed"}}"#
        case (.get,"playlistItems"):
            #expect(fields["playlistId"] == "PLprivate")
            rows = videoWrites == 0 ? "" :
                #"{"id":"entry78","etag":"i1","snippet":{"title":"Festival","channelId":"\#(Self.channel)","playlistId":"PLprivate","position":0,"publishedAt":"2026-12-01T17:01:00Z","resourceId":{"kind":"youtube#video","videoId":"film0000078"}}}"#
        case (.post(let payload),"playlistItems"):
            #expect(payload == .object(["snippet":.object(["playlistId":.string("PLprivate"),
                "resourceId":.object(["kind":.string("youtube#video"),"videoId":.string("film0000078")])])]))
            videoWrites += 1
            throw ServiceTransportError.timeout
        default: throw ComponentAdapterError.denied
        }
        return .init(status:200,headers:[:],body:Data(#"{"items":[\#(rows)]}"#.utf8))
    }

    nonisolated func movies(as account: String = subject) -> TraktAPI {
        TraktAPI(subject:account,generation:UUID(),now:.now) { try await self.trakt($0,$1,$2) }
    }

    private func trakt(_ path: [String], _ query: [URLQueryItem], _ body: ServiceCommand?) throws -> ServiceResponse {
        let resource = path.joined(separator:"/")
        if let body {
            guard resource == "sync/watchlist", case .post(let payload) = body else { throw ComponentAdapterError.denied }
            #expect(payload == .object(["movies":.array([.object(["ids":.object(["trakt":.int(78)])])])]))
            filmWrites += 1
            throw ServiceTransportError.connection
        }
        let json: String
        switch resource {
        case "users/settings":
            json = #"{"user":{"ids":{"trakt":3,"uuid":"\#(Self.subject)"}}}"#
        case "movies/78": json = Self.film
        case "sync/watchlist/movies":
            json = filmWrites == 0 ? "[]" : #"[{"type":"movie","movie":\#(Self.film)}]"#
        case "sync/ratings/movies","sync/history/movies/78","sync/progress/up_next": json = "[]"
        default: throw ComponentAdapterError.denied
        }
        var headers = ["content-type":"application/json"]
        if let limit = query.first(where:{ $0.name == "limit" })?.value {
            headers["x-pagination-page"] = "1"
            headers["x-pagination-limit"] = limit
            headers["x-pagination-item-count"] = json == "[]" ? "0" : "1"
            headers["x-pagination-page-count"] = "1"
        }
        return .init(status:200,headers:headers,body:Data(json.utf8))
    }
}

extension EcoQ04Tests {
    @Test func separateListIdentitiesReconcileWithoutReplaying() async throws { try await editLists([:]) }

    private func editLists(_ ops: [String:CJ]) async throws {
        let store = Q04Lists()
        let select = CJ.object(["resource":.string(Q04Lists.channel),"playlist":.string("PLprivate"),"video":.string("film0000078")])
        let preview = try await store.video("preview",select)
        try contract(ops,"youtube.preview",select,preview)
        #expect(preview["visibility"] == .string("private") && preview["duplicates"] == .string("0"))
        let videoRow = try #require(preview["items"]?.list.first)
        let movies = store.movies()
        let detail = CJ.object(["resource":.string("me"),"query":.string("movie:78")])
        let details = try await movies.read("detail",detail,caller:"view")
        try contract(ops,"trakt.detail",detail,details)
        let filmRow = try #require(details["items"]?.list.first)
        #expect(filmRow["title"] == videoRow["title"] && filmRow["listed"] == .bool(false))
        // Mirror the native View inputs, not the full preview rows.
        var fields = try #require(select.objectValue)
        for key in ["duplicates","preview","revision","visibility"] { fields[key] = preview[key] }
        let video = CJ.object(fields)
        let addVideo = try #require(EcoN12.routes.first { $0.operation == "add" })
        #expect(Set(fields.keys) == addVideo.inputs)
        var target: [String:CJ] = ["resource":.string("me")]
        for key in ["title","key","version"] { target[key] = filmRow[key] }
        let film = CJ.object(target)
        let addMovie = try #require(EcoN13.routes.first { $0.operation == "add" })
        #expect(Set(target.keys) == addMovie.inputs)
        try contract(ops,"youtube.add",video)
        try contract(ops,"trakt.add",film)
        await #expect(throws:ComponentAdapterError.denied) {
            try await store.video("add",video,owner:"UC0000000000000000000002")
        }
        await #expect(throws:ComponentAdapterError.denied) {
            try await store.movies(as:"q04-trakt-viewer-002").write("add",film)
        }
        await #expect(throws:ComponentAdapterError.conflict) { try await store.movies().write("add",film) }
        #expect(await store.videoWrites == 0)
        #expect(await store.filmWrites == 0)
        await #expect(throws:ServiceTransportError.timeout) { try await store.video("add",video) }
        await #expect(throws:ServiceTransportError.connection) { try await movies.write("add",film) }
        let items = CJ.object(["resource":.string(Q04Lists.channel),"query":.string("PLprivate")])
        let onVideo = try await store.video("items",items)
        try contract(ops,"youtube.items",items,onVideo)
        #expect(onVideo["source"] == .string("YouTube"))
        let entry = try #require(onVideo["items"]?.list.first)
        #expect(entry["item"] == .string("entry78"))
        #expect(entry["url"] == .string("https://www.youtube.com/watch?v=film0000078"))
        let newMovies = store.movies()
        let watchlist = CJ.object(["resource":.string("me"),"kind":.string("movie"),"page":.string("1")])
        let onMovies = try await newMovies.read("watchlist",watchlist,caller:"view")
        try contract(ops,"trakt.watchlist",watchlist,onMovies)
        #expect(onMovies["items"]?.list.first?["key"] == .string("movie:78"))
        let widget = try await newMovies.read("upnext",.object([:]),caller:"widget")
        #expect(widget["items"] == .array([]))
        await #expect(throws:ComponentAdapterError.conflict) { try await store.video("add",video) }
        await #expect(throws:ComponentAdapterError.conflict) { try await newMovies.write("add",film) }
        #expect(await store.videoWrites == 1)
        #expect(await store.filmWrites == 1)
    }

    @Test func displayAndMutationGrantsStayIndependent() throws {
        #expect(EcoN10.reviewedMCP.isEmpty)
        for route in EcoN10.routes + EcoN11.routes + EcoN12.routes + EcoN13.routes {
            if route.action != "read" {
                #expect(!route.callers.contains("widget"))
                #expect(!route.callers.contains("agent") || (route.profile == "wordpress" && route.operation == "create"))
            }
            if route.profile == "youtube" || route.profile == "trakt" {
                #expect(route.uses == (route.operation == "shortlist" ? [.display,.localModel] : [.display]))
                if route.profile == "youtube" {
                    #expect(route.scopes == (route.action == "read" ? ["read"] : ["read","write"]))
                } else { #expect(route.scopes == ["public"]) }
            }
        }
        let upload = try #require(EcoN11.routes.first { $0.operation == "upload" })
        let publish = try #require(EcoN11.routes.first { $0.operation == "publish" })
        #expect(upload.scopes == ["posts.read","media.upload"])
        #expect(publish.scopes == ["posts.read","posts.publish"])
        #expect(upload.uses == [.display] && publish.uses == [.display])
    }
}

#if DEBUG
extension EcoQ04Tests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_TEST_Q04_PACKS"] != nil))
    func fourPackagesAndPairedManagement() async throws {
        let root = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_Q04_PACKS"])
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        let registry = ComponentRegistry(workspace:service.host.directory,testImports:true)
        let gateway = OperationGateway(registry:registry)
        func manage(_ action: [String:CJ], _ device: UUID) async throws -> CJ {
            var input = action
            input["revision"] = .int(await service.store.snapshot().contextRevision ?? 0)
            return try await gateway.manage(.object(input),device:device,service:service)
        }
        var keys = [String]()
        var ops = [String:CJ]()
        let profiles = [("canva","canva"),("wordpress","wordpress"),("youtube","youtube"),("movies","trakt")]
        for (index,pair) in profiles.enumerated() {
            let (id, profile) = pair
            let bytes = try Data(contentsOf:URL(filePath:root).appending(path:id + "-1.0.0.zip"))
            let install: [String:CJ] = ["action":.string("install"),"zip":.string(bytes.base64EncodedString()),
                                        "hostCapabilities":HostCapability.advertisement]
            let response = try await manage(install,index.isMultiple(of:2) ? fixture.peer : fixture.owner)
            let key = try response.field("installation")
            keys.append(key)
            let state = await service.store.snapshot()
            let package = try #require(state.installed?[key])
            try registry.verifyContents(package)
            #expect(package.github == nil && package.manifest.id == id)
            let entry = try #require(package.definitions?["connector/" + profile + ".json"])
            let definitions = try #require(entry["operations"]?.arrayValue)
            let routes = ServiceHost.adapters.flatMap { $0.routes }.filter { $0.profile == profile }
            for route in routes {
                let op = try #require(definitions.first { $0["id"] == .string(route.operation) })
                #expect(op["execution"]?["action"] == .string(route.action))
                #expect(Set(op["availability"]?.strings ?? []) == route.callers)
                #expect(Set(op["input"]?["properties"]?.objectValue?.keys.map { $0 } ?? []) == route.inputs)
                if route.action != "read" {
                    #expect(ComponentInvocation.needsApproval(op,payload:.object(["readOnly":.bool(true)])))
                }
                ops[profile + "." + route.operation] = op
            }
        }
        #expect(Set(keys).count == 4 && ops.count == 47)
        try await publishStory(ops)
        try await editLists(ops)
        for (index,key) in keys.enumerated() {
            _ = try await manage(["action":.string("uninstall"),"installation":.string(key)],
                                 index.isMultiple(of:2) ? fixture.owner : fixture.peer)
            let state = await service.store.snapshot()
            #expect(state.installed?[key] == nil)
            for retained in keys.dropFirst(index+1) { #expect(state.installed?[retained] != nil) }
        }
    }
}
#endif
