import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct ComponentDriveActionTests {
    typealias J = ComponentJSON
    typealias Profile = ComponentStorageProfile
    private let title = "$result.digest"
    private let fields = J.object(["folder":.string(""),"page":.number(1)])
    private let handle = J.string(String(repeating:"a",count:64))
    private let digest = J.string(String(repeating:"b",count:64))
    private let directory = J.string(String(repeating:"c",count:64))
    private let names = ["browse","details","preview","download","export","upload","list","read","versions","rename","move","mkdir"]
    private var local: J { .object(["name":.string("Report.txt"),"handle":handle]) }
    private var file: J {
        .object(["id":.string("File"),"title":.string(title),"type":.string("file"),
                 "version":.string("V"),"downloadable":.bool(true),"size":.number(12)])
    }
    private var doc: J {
        file.updating("size",nil).updating("downloadable",.bool(false)).updating("exportFormats",.array([.string("pdf"),.string("docx")]))
    }
    private func listing(_ row: J, root: String = "R") -> [String:J] {
        ["browse":.object(["status":.string("ok"), "resource":.string(root),"folder":.string(""),"version":.string("V1"),
                           "canAdd":.bool(true),"items":.array([row])]),
         "list":.object(["directory":directory,"items":.array([local])])]
    }

    private func storage(_ profile: Profile = .googledrive, output: Bool = true, source: Bool = true,
                         scopes: [String]? = nil, excluded: [String] = []) -> ComponentStorageContext {
        let root = J.string(profile == .onedrive ? "D/F" : "R")
        var grants = [String:J]()
        if output { grants["output"] = .object(["resource":root,"actions":.array([.string("create")])]) }
        if source { grants["source"] = .object(["resource":root,"actions":.array([.string("list"),.string("read")])]) }
        return ComponentStorageContext(profile:profile,account:.object(["entry":.string(profile.rawValue),
            "declaration":.string(profile.rawValue),"method":.string(profile.method),"origin":.string(profile.origin),
            "scopes":.array((scopes ?? profile.permissions).map(J.string))]),
            binding:.object(["resources":.array([root]),"fileSelections":.object(grants),
                "operations":.array(names.filter { !excluded.contains($0) }.map(J.string))]))
    }

    private func grants(_ storage: ComponentStorageContext) -> ComponentDriveActions {
        let ops = names.map { name -> J in
            let file = ["read","list"].contains(name)
            let write = ["download","export","upload","mkdir"].contains(name)
            let verb = write ? "create" : (["rename","move"].contains(name) ? "update" : "read")
            let execution = J.object(["adapter":.string("host"),"version":.number(1),
                "capability":.string(file ? "file":"service"),"action":.string(file ? name : verb)])
                .updating("profile",file ? nil : .object(["id":.string(storage.profile.rawValue)]))
            return J.object(["id":.string(name),"availability":.array([.string("view")]),"execution":execution])
                .updating("connection",file ? nil : .string(storage.profile.rawValue))
        }
        return ComponentDriveActions(profile:storage.profile,storage:storage,operations:ops)
    }

    private func action(_ id: String) -> J {
        let base: [String:J] = ["resource":.string("$data.browse.resource"),"folder":.string("$data.browse.folder")]
        var input = base
        if id == "read" { input = ["handle":.string("$row.handle")] }
        else if id == "upload" {
            input["folderVersion"] = .string("$data.browse.version")
            for key in ["handle","name","digest"] { input[key] = .string("$result." + key) }
        } else {
            input["id"] = .string("$row.id")
            input["version"] = .string("$row.version")
            if id == "download" || id.hasPrefix("export") {
                input["name"] = .string("$row.title")
                input["directory"] = .string("$data.list.directory")
            }
            if id.hasPrefix("export") { input["format"] = .string(String(id.dropFirst(6))) }
        }
        return .object(["id":.string(id),"operation":.string(id.hasPrefix("export") ? "export" : id),"input":.object(input)])
    }

    private func page() throws -> ComponentPage {
        let sources = ["browse","list"].map { J.object(["id":.string($0),"operation":.string($0)]) }
        return try ComponentPage(.object(["title":.string("Drive"),"dataSources":.array(sources),
            "actions":.array((names + ["exportpdf","exportdocx","exportxlsx","exportpptx"]).map(action)),
            "layout":.array([.object(["type":.string("text"),"text":.string("Drive")])])]))
    }

    @Test func actionsFollowBothGrantsAndTheExactSelectedItem() throws {
        let page = try page()
        func shows(_ id: String, _ row: J, _ scope: ComponentStorageContext, directory: Bool = true) -> Bool {
            let node = id == "page" ? J.object(["type":.string("number"),"id":.string("page")]) :
                J.object(["type":.string("button"),"action":.string(id)])
            var data = listing(row,root:scope.profile == .onedrive ? "D/F" : "R")
            if !directory { data["list"] = nil }
            return grants(scope).shows(node,page:page,row:row,data:data,fields:fields)
        }
        let file = self.file.updating("title",.string("Note.txt"))
        let folder = file.updating("type",.string("folder"))
        let limited = storage(scopes:["drive.list"])
        #expect(shows("details",folder,limited))
        for key in ["preview","download","page"] {
            #expect(shows(key,file,storage()))
            #expect(!shows(key,file,limited))
            #expect(!shows(key,folder,storage()))
            #expect(!shows(key,doc,storage()))
            #expect(!shows(key,file.updating("downloadable",nil),storage()))
            #expect(!shows(key,file,storage(excluded:["preview","download"])))
        }
        for profile in [Profile.googledrive,.onedrive] {
            let scope = storage(profile)
            for row in [file.updating("title",.string("Not supported.zip")),
                        file.updating("size",.number(Double(FilePreviewSupport.textLimit + 1)))] {
                #expect(!shows("preview",row,scope))
                #expect(!shows("page",row,scope))
                #expect(shows("download",row,scope))
            }
            for size in [J.number(-1), .number(Double((32 << 20) + 1)), .null] {
                let row = file.updating("size",size)
                #expect(!shows("preview",row,scope))
                #expect(!shows("download",row,scope))
                #expect(shows("details",row,scope))
            }
        }
        #expect(shows("preview",file,storage(output:false,source:false),directory:false))
        #expect(!shows("download",file,storage(output:false)))
        #expect(!shows("download",file,storage(),directory:false))
        #expect(shows("exportpdf",doc,storage()))
        #expect(!shows("exportpdf",doc,storage(scopes:["drive.list","drive.read"])))
        #expect(!shows("exportpdf",doc,storage(excluded:["export"])))
        #expect(!shows("exportpdf",doc,storage(),directory:false))
        #expect(!shows("exportxlsx",doc,storage()))
        #expect(shows("versions",file,storage(.onedrive)))
        #expect(!shows("versions",folder,storage(.onedrive)))
        #expect(shows("preview",file.updating("downloadable",nil),storage(.onedrive)))
        #expect(!shows("download",file,storage(.onedrive,output:false)))
        #expect(!shows("rename",file,storage(.onedrive,scopes:["drive.read"])))
    }

    @Test func exportUsesTheLiteralTitleAndTheSupportedFormatOnly() throws {
        let drive = grants(storage()), page = try page()
        var form = ComponentActionForm()
        form.fields = fields
        for format in ["pdf","docx","xlsx","pptx"] {
            let row = doc.updating("exportFormats",.array([.string(format)]))
            let export = action("export" + format)
            let values = listing(row)
            let input = try drive.request(export,row:row,data:values,page:page,form:&form)
            #expect(input["name"] == .string(title + "." + format))
            #expect(input["directory"] == directory && input["format"] == .string(format))
            let forged = export.updating("input",export["input"]?.updating("name",.string("Other")))
            #expect(throws:ComponentPage.Invalid.self) {
                try drive.request(forged,row:row,data:values,page:page,form:&form)
            }
            #expect(throws:ComponentPage.Invalid.self) {
                try drive.request(export,row:row,data:listing(file),page:page,form:&form)
            }
            #expect(throws:ComponentPage.Invalid.self) {
                try drive.request(export,row:row,data:listing(row,root:"Other"),page:page,form:&form)
            }
        }
        let downloaded = try drive.request(action("download"),row:file,data:listing(file),page:page,form:&form)
        #expect(downloaded["name"] == file["title"])
    }

    @Test func localListWaitsForAValidRemoteGrant() async throws {
        let page = try page()
        func fetch(_ storage: ComponentStorageContext?, _ result: J?) async throws -> [String] {
            let access = storage.map(grants) ?? ComponentDriveActions(profile:.googledrive,storage:nil,operations:[])
            var invoked = [String]()
            _ = try await PageReadBatch.load(page,fields:fields,driveActions:access,invoke:{ source in
                invoked.append(source.fieldID)
                return .object(["status":.string("ok"),"data":result ?? .null])
            },accept:{ _ in true },purge:{ _ in })
            return invoked
        }
        let browse = try #require(listing(file)["browse"])
        #expect(try await fetch(nil,browse).isEmpty)
        #expect(try await fetch(storage(excluded:["browse"]),browse).isEmpty)
        #expect(try await fetch(storage(output:false,source:false),browse) == ["browse"])
        #expect(try await fetch(storage(),browse.updating("status",.string("restricted"))) == ["browse"])
        #expect(try await fetch(storage(),browse.updating("resource",.string("Other"))) == ["browse"])
        #expect(try await fetch(storage(output:false),browse.updating("canAdd",nil)) == ["browse"])
        #expect(try await fetch(storage(output:false),browse.updating("canAdd",.bool(false))) == ["browse"])
        #expect(try await fetch(storage(output:false),browse) == ["browse","list"])
        #expect(try await fetch(storage(source:false),browse) == ["browse","list"])
    }

    @Test func uploadConsumesItsOwnReviewOnce() throws {
        let page = try page()
        for profile in [Profile.googledrive,.onedrive] {
            let drive = grants(storage(profile))
            var form = ComponentActionForm()
            form.fields = fields
            let another = local.updating("handle",directory)
            var values = listing(file,root:profile == .onedrive ? "D/F" : "R")
            values["list"] = .object(["items":.array([local,another])])
            func review() throws {
                _ = try drive.request(action("read"),row:local,data:values,page:page,form:&form)
                form.result = local.updating("digest",digest)
            }
            try review()
            #expect(throws:ComponentPage.Invalid.self) {
                try drive.request(action("upload"),row:another,data:values,page:page,form:&form)
            }
            #expect(form.result == nil)
            try review()
            let input = try drive.request(action("upload"),row:local,data:values,page:page,form:&form)
            #expect(input["name"] == local["name"] && input["handle"] == handle && input["digest"] == digest)
            #expect(throws:ComponentPage.Invalid.self) {
                try drive.request(action("upload"),row:local,data:values,page:page,form:&form)
            }
        }
    }
}

#if DEBUG
extension ComponentDriveActionTests {
    /// Run with the unmodified, verified archives extracted under
    /// AIDES_STORAGE_PACKAGES/{googledrive,onedrive}. No real account or TCC.
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_DRIVE_RENDER"] != nil))
    func actualDriveButtonsAndLanguage() async throws {
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app,kAXWindowsAttribute as CFString,&windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let dir = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_DRIVE_RENDER"]))
        let root = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_STORAGE_PACKAGES"]))
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        let suite = "aides.drive.actions." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        try await DesktopLocalization.$shared.withValue(local) {
            for profile in [Profile.googledrive,.onedrive] {
                let google = profile == .googledrive
                func load(_ path:String) throws -> J {
                    let url = root.appending(path:profile.rawValue).appending(path:path)
                    return try JSONDecoder().decode(J.self,from:Data(contentsOf:url))
                }
                let connector = try UnpackedComponentFixture(at: root.appending(path: profile.rawValue)).connector(profile.rawValue)
                let tables = ["en":try load("locales/en.json"),"zh-Hans":try load("locales/zh-Hans.json")]
                let raw = try load(google ? "views/files.json" : "views/transfer.json")
                let access = ComponentDriveActions(profile:profile,storage:storage(profile,source:false),
                    operations:connector.items("operations"))
                let row = (google ? doc : file).updating("title",.string(google ? "Quarterly report":"Quarterly report.txt"))
                let data = listing(row,root:google ? "R" : "D/F")
                for dark in [false,true] {
                    let language = dark ? "zh-Hans":"en"
                    local.language = dark ? .simplifiedChinese:.english
                    let page = try ComponentPage(raw,tables:tables,preferences:[language])
                    let column = PageColumn("type",in:.null,page:page,drive:access)
                    #expect(column.display(.string("file")) == tables[language]?.text("ui.type.file"))
                    #expect(column.display(.string("untrusted")) == "untrusted")
                    #expect(PageColumn("title",in:.null,page:page,drive:access).display(.string("file")) == "file")
                    let size = CGSize(width:dark ? 420:660,height:1280)
                    let typography = DesktopTypography(ui:dark ? 18:14)
                    let expected = google ? "exportpdf" : "download"
                    var submitted = [String]()
                    var sent: J?
                    var form = ComponentActionForm()
                    form.fields = try #require(raw["state"])
                    let renderer = ComponentRenderer(page:page,data:data,state:.constant(form.fields),
                        perform:{ id, row in
                            submitted.append(id)
                            guard let action = page.action(id) else { Issue.record("Missing drive action"); return }
                            do { sent = try access.request(action,row:row,data:data,page:page,form:&form) }
                            catch { Issue.record(error) }
                        },navigate:{ _ in },connector:.object(["name":.string("Studio Demo")]),
                        refresh:{},driveActions:access)
                    let body = ScrollView { renderer.padding(12) }
                        .frame(width:size.width,height:size.height)
                        .background(Color(nsColor:.windowBackgroundColor))
                        .environment(\.desktopTypography,typography).environment(\.colorScheme,dark ? .dark : .light)
                        .font(typography.uiFont(.body))
                    let host = NSHostingView(rootView:body)
                    let window = NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:.titled,backing:.buffered,defer:false)
                    window.appearance = NSAppearance(named:dark ? .darkAqua:.aqua)
                    window.isReleasedWhenClosed = false
                    window.ignoresMouseEvents = true
                    window.alphaValue = 0
                    window.contentView = host
                    defer { window.close() }
                    window.orderBack(nil)
                    @MainActor func capture(_ suffix: String) async throws {
                        try await Task.sleep(for:.milliseconds(230))
                        host.layoutSubtreeIfNeeded()
                        let image = try #require(host.bitmapImageRepForCachingDisplay(in:host.bounds))
                        host.cacheDisplay(in:host.bounds,to:image)
                        let png = try #require(image.representation(using:.png,properties:[:]))
                        try png.write(to:dir.appending(path:profile.rawValue + "-" + language + suffix + ".png"))
                    }
                    // Help text wraps differently with language, font and width.
                    // Press only controls in this test's own window.
                    @MainActor func press(_ identifier: String) throws {
                        try #require(AXUIElementCopyAttributeValue(app,kAXWindowsAttribute as CFString,&windows) == .success)
                        _ = host.accessibilityHitTest(window.convertPoint(toScreen:.init(x:20,y:20)))
                        var pending: [AnyObject] = [host]
                        var seen = Set<ObjectIdentifier>()
                        var matches = [AnyObject]()
                        while let item = pending.popLast(), seen.count < 500 {
                            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                            if item.accessibilityIdentifier?() == identifier, item.accessibilityRole?() == .button {
                                matches.append(item)
                            }
                            pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                        }
                        try #require(matches.count == 1, "Expected one \(identifier) in \(profile.rawValue) \(language)")
                        try #require(matches[0].accessibilityPerformPress?() == true)
                    }
                    try await capture("-collapsed")
                    try press("component-record")
                    try await capture("-open")
                    #expect(sent == nil)
                    #expect(submitted.isEmpty)
                    try press("component-action-" + expected)
                    try await Task.sleep(for:.milliseconds(120))
                    #expect(submitted == [expected])
                    #expect(sent?["name"] == .string(google ? "Quarterly report.pdf":"Quarterly report.txt"))
                    #expect(sent?["directory"] == directory)
                }
            }
        }
    }
}
#endif

extension ComponentDriveActionTests {
    @Test func separateLocalRolesAndUntrustedBrowseResponses() throws {
        let data = listing(doc)
        let browse = try #require(data["browse"])
        let files = try #require(data["list"])
        let view = grants(storage())
        let singleFile = browse.updating("canAdd",.bool(false))
        let output = view.projection(files,source:"list",browse:singleFile,fields:fields)
        #expect(output["directory"] == directory && output.items("items").isEmpty)
        let source = grants(storage(output:false)).projection(files,source:"list",browse:browse,fields:fields)
        #expect(source["directory"] == nil && source.items("items") == [local])
        for key in ["version","resource","folder","status"] {
            let invalid = browse.updating(key,nil)
            #expect(view.projection(invalid,source:"browse",browse:nil,fields:fields).items("items").isEmpty)
            #expect(view.projection(files,source:"list",browse:invalid,fields:fields) == .null)
        }
    }

    @Test func legacyOneDriveSearchAndMoveUseDifferentReviews() throws {
        let search = J.object(["id":.string("search"),"operation":.string("browse"),"input":.object([
            "resource":.string("$data.browse.resource"),"folder":.string("$data.browse.folder"),"query":.string("$state.query")])])
        let destination = J.object(["id":.string("destination"),"operation":.string("browse"),"input":.object([
            "resource":.string("$data.browse.resource"),"folder":.string("$state.destination")])])
        let move = action("move").updating("input",action("move")["input"]?.updating("destination",.string("$state.destination"))
            .updating("destinationVersion",.string("$result.version")))
        let page = try ComponentPage(.object(["title":.string("Drive"),"actions":.array([search,destination,move]),
            "layout":.array([.object(["type":.string("text"),"text":.string("Drive")])])]))
        let drive = grants(storage(.onedrive))
        var form = ComponentActionForm()
        form.fields = fields.updating("query",.string("report")).updating("destination",.string("next"))
        let data = listing(file,root:"D/F")
        let result = J.object(["resource":.string("D/F"),"folder":.string("next"),"version":.string("D1")])
        let request = try drive.request(search,row:.null,data:data,page:page,form:&form)
        #expect(request["query"] == .string("report"))
        form.result = result
        #expect(throws:ComponentPage.Invalid.self) { try drive.request(move,row:file,data:data,page:page,form:&form) }
        _ = try drive.request(destination,row:file,data:data,page:page,form:&form)
        form.result = result
        let input = try drive.request(move,row:file,data:data,page:page,form:&form)
        #expect(input["destinationVersion"] == .string("D1"))
    }
}
