import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct ComponentStorageFolderTests {
    typealias Profile = ComponentStorageProfile

    func context(_ profile: Profile) -> ComponentStorageContext {
        let account = ComponentJSON.object(["id":.string("1234ABCD"),"name":.string("Studio")])
        let binding = ComponentJSON.object(["resources":.array([.string(profile == .onedrive ? "D/F" : "dav")]),
            "operations":.array([.string("browse"),.string("upload")]),
            "fileSelections":.object(["output":.object(["name":.string("Reports")])])])
        return .init(profile:profile,account:account,binding:binding)
    }

    func listing(_ profile: Profile, current: String, resource: String = "D/F") -> ComponentStorageFolders? {
        let drive = profile == .onedrive
        let key = drive ? "folder" : "path"
        let source = ComponentJSON.object(["id":.string("browse"),"operation":.string("browse"),
            "input":.object([key:.string("$state." + key),"offset":.string("$state.offset")])])
        let prefix = current.isEmpty ? "" : current + "/"
        let name = "归档 50%"
        let row = ComponentJSON.object([drive ? "title" : "name":.string(name),drive ? "type" : "kind":.string("folder"),
            "path":.string(prefix + (drive ? "I" : name)),"id":.string("I")])
        let result = ComponentJSON.object(["status":.string("partial"),"resource":.string(resource),key:.string(current),
            "items":.array([row,row,row.updating("path",.string(prefix + "X/Y")),row.updating("path",.string("other/I")),
                            row.updating(drive ? "type" : "kind",.string("file"))])])
        return ComponentStorageFolders(storage:context(profile),source:source,fields:.object([key:.string(current)]),result:result)
    }

    @Test func singleLevelOnlyWithNoParentBeyondRootOrCrossDrive() throws {
        let root = try #require(listing(.onedrive,current:""))
        #expect(root.parent == nil && root.children.map(\.path) == ["I"])
        #expect(listing(.onedrive,current:"",resource:"D/Other") == nil)
        let folder = try #require(listing(.onedrive,current:"P/Q"))
        let fields = ComponentJSON.object(["folder":.string("P/Q")])
        #expect(folder.moving(to:"P/Q/I",fields:fields)?.text("folder") == "P/Q/I")
        #expect(folder.moving(to:"P",fields:fields)?.text("folder") == "P")
        #expect(folder.moving(to:"P/Q/I",fields:fields.updating("folder",.string("P/q"))) == nil)
        #expect(folder.moving(to:"P/Q/../other",fields:fields) == nil)
    }

    @Test func webDAVNavigationResetsOldItemVersionAndPage() throws {
        let folder = try #require(listing(.webdav,current:"Test"))
        let fields = ComponentJSON.object(["path":.string("Test"),"offset":.number(50),"item":.string("Test/file"),
            "etag":.string("\"one\""),"localOffset":.number(200)])
        #expect(folder.children.map(\.path) == ["Test/归档 50%"])
        let next = try #require(folder.moving(to:"Test/归档 50%",fields:fields))
        #expect(next["offset"] == .number(0) && next["localOffset"] == .number(200))
        #expect(next["item"] == .string("") && next["etag"] == .string(""))
        #expect(folder.moving(to:"",fields:fields)?["path"] == .string(""))
        #expect(folder.moving(to:"https://elsewhere.example/",fields:fields) == nil)
    }

    #if DEBUG
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_STORAGE_EVIDENCE"] != nil))
    func isolatedNativeStorageViews() async throws {
        let dir = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_STORAGE_EVIDENCE"]))
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        let suite = "aides.storageui." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        let workspace = Workspace(preview:true)
        let client = ComponentClient(area:UUID()) { _ in throw ServerError.invalidResponse }
        try await DesktopLocalization.$shared.withValue(local) {
            for profile in Profile.allCases {
                let drive = profile == .onedrive
                let name = profile.rawValue
                let choice = ComponentJSON.object(["id":.string(name),"origin":.string(profile.origin)])
                let service = ComponentJSON.object(["connections":.array([choice]),"operations":.array([
                    .object(["connection":.string(name),"execution":.object(["adapter":.string("host")])])])])
                let item = ComponentJSON.object(["id":.string("test"), "manifest":.object(["id":.string(name),
                    "name":.string(profile.title),"version":.string("1.0.0")]),"connectors":.object([name:service])])
                let draft = ComponentAccountDraft(name:"Studio",declaration:name,method:profile.method,
                    subject:drive ? "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:Demo" : "demo",scopeText:profile.required,
                    endpoint:drive ? "" : "https://dav.example.org:8443/Studio/")
                let oauth = ComponentJSON.object(["origin":.string(profile.origin),"declaration":.string(name),
                    "scopes":.array(profile.permissions.map(ComponentJSON.string))])
                for dark in [false,true] {
                    local.language = dark ? .simplifiedChinese : .english
                    let typography = DesktopTypography(ui:dark ? 18 : 14)
                    let editor = ComponentAccountEditor(preview:workspace,client:client,item:item,entry:choice,draft:draft,
                        profiles:drive && !dark ? [oauth] : [])
                    let toolbar = ComponentStorageToolbar(storage:context(profile),
                        folders:listing(profile,current:"Work"),move:{ _ in })
                    for (kind,body,width,height) in [("account",AnyView(editor),540,605),
                            ("folder",AnyView(toolbar.padding(14)),dark ? 334 : 470,240)] {
                        let view = NSHostingView(rootView:body.frame(width:CGFloat(width),height:CGFloat(height))
                            .background(Color(nsColor:.windowBackgroundColor))
                            .environment(\.desktopTypography,typography).environment(\.colorScheme,dark ? .dark : .light)
                            .font(typography.uiFont(.body)))
                        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:width,height:height),
                            styleMask:.borderless,backing:.buffered,defer:false)
                        window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                        window.isReleasedWhenClosed = false
                        defer { window.close() }
                        window.contentView = view
                        view.layoutSubtreeIfNeeded()
                        try await Task.sleep(for:.milliseconds(120))
                        view.layoutSubtreeIfNeeded()
                        let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                        view.cacheDisplay(in:view.bounds,to:image)
                        let bytes = try #require(image.representation(using:.png,properties:[:]))
                        let filename = name + "-" + kind + (dark ? "-zh-dark.png" : "-en-light.png")
                        try bytes.write(to:dir.appending(path:filename))
                    }
                }
            }
        }
    }
    #endif
}
