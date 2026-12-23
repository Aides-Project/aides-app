import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ComponentGitPageTests {
    private func json(_ text: String) throws -> ComponentJSON {
        try JSONDecoder().decode(ComponentJSON.self, from: Data(text.utf8))
    }

    @Test func restrictAndClearOnlyReviewedGitSelections() throws {
        let page = try ComponentPage(json(#"""
        {"title":"Repo","layout":[{"type":"text"}],
         "dataSources":[{"id":"source","operation":"scan"}],
         "actions":[{"id":"first","operation":"begin","input":{"paths":"$state.f"}},
                    {"id":"last","operation":"finish","input":{"paths":"$state.g","message":"$state.m"}}]}
        """#))
        let definition = try json(#"""
        {"operations":[
        {"id":"scan","resources":["repository"],"execution":{"adapter":"host","version":1,"capability":"command","profile":{"id":"git"},"action":"status"}},
        {"id":"begin","resources":["repository"],"execution":{"adapter":"host","version":1,"capability":"command","profile":{"id":"git"},"action":"stage"}},
        {"id":"finish","resources":["repository"],"execution":{"adapter":"host","version":1,"capability":"command","profile":{"id":"git"},"action":"commit"}}]}
        """#)
        let grant = try json(#"{"kind":"connector","enabled":true,"id":"g","installation":"x","area":"a","version":1,"operations":["scan","begin","finish"],"resources":["demo"]}"#)
        let view = try json(#"{"kind":"view","enabled":true,"connector":"g","installation":"x","area":"a","connectorVersion":1}"#)
        let record = try json(#"{"clean":false,"head":"id","reason":"","repository":"demo"}"#)
        func preview(_ grant:ComponentJSON, _ status:ComponentJSON) -> GitPage? {
            GitPage(definition:definition,grant:grant,view:view,page:page,data:["source":status])
        }
        let first = try #require(page.action("first"))
        let last = try #require(page.action("last"))
        let git = try #require(preview(grant,record))
        #expect(git.allows(first) && git.allows(last) && git.clean == false && git.head == "id")
        let partial = try #require(preview(grant.updating("operations",.array([.string("scan"),.string("begin")])),record))
        #expect(partial.allows(first) && !partial.allows(last))
        #expect(preview(grant.updating("version",.number(2)),record) == nil)
        #expect(preview(grant.updating("enabled",.bool(false)),record) == nil)
        #expect(preview(grant.updating("installation",.string("other")),record) == nil)
        for denied in [ComponentJSON.null, record.updating("repository",.string("other")), record.updating("reason",nil)] {
            #expect(preview(grant,denied)?.allows(first) == false)
        }
        for reason in ["detached","conflict","identity","policy","unsupported"] {
            let blocked = try #require(preview(grant,record.updating("reason",.string(reason))))
            #expect(!blocked.allows(first) && !blocked.allows(last) && blocked.restriction != nil)
        }
        let draft = try json(#"{"f":["one"],"g":["two"],"m":"draft","query":"retain"}"#)
        #expect(git.clearSelections(after:first,output:.null,page:page,fields:draft) == draft)
        let staged = git.clearSelections(after:first,output:try json(#"{"status":"staged"}"#),page:page,fields:draft)
        #expect(staged == (try json(#"{"f":[],"g":[],"m":"draft","query":"retain"}"#)))
        let rows = try json(#"""
        [{"path":"source","label":"M source","index":"","worktree":"M"},
         {"path":"draft","label":"A draft","index":"A","worktree":"M"},
         {"path":"[sensitive]","label":"[sensitive]","index":"","worktree":"?"}]
        """#)
        let selection = try json(#"{"type":"multiselect","source":"source","fields":["path","label"],"id":"f"}"#)
        let updated = try #require(preview(grant,record.updating("items",rows)))
        #expect(updated.refreshed(from:git,page:page,fields:draft) == staged)
        #expect(updated.refreshed(from:updated,page:page,fields:draft) == draft)
        #expect(updated.choices(selection,page:page)?.map(\.0) == ["source"])
        #expect(updated.choices(selection.updating("id",.string("g")),page:page)?.map(\.0) == ["draft"])
        let index = PageColumn("index",in:selection,page:page)
        #expect(index.display(.string("")) == "")
        #expect(updated.column(index,in:selection).display(.string("")) == "—")
        #expect(updated.column(index,in:selection).display(.string("M")) == "M")
        let done = git.clearSelections(after:last,output:try json(#"{"status":"committed"}"#),page:page,fields:draft)
        #expect(done == (try json(#"{"f":[],"g":[],"m":"","query":"retain"}"#)))
    }
}

#if DEBUG
import AppKit
import SwiftUI

extension ComponentGitPageTests {
    /// An opt-in fixture captured from a disposable host, with synthetic Git
    /// authors and paths. No app session, credential store or operation replay.
    @MainActor @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_GIT_FIXTURE"] != nil))
    func pairedNativePreview() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_GIT_FIXTURE"])
        let root = URL(fileURLWithPath:path)
        func read(_ name:String) throws -> ComponentJSON {
            try JSONDecoder().decode(ComponentJSON.self,from:Data(contentsOf:root.appending(path:name+".json")))
        }
        let envelope = try read("page")
        let grant = try #require(envelope["grant"]), view = try #require(envelope["view"])
        let definition = try #require(envelope["installed"]?["connectors"]?[grant.text("entry")])
        let tables = try #require(envelope["installed"]?["locales"]?.objectValue)
        let data = try #require(read("status").objectValue)
        let folder = root.appending(path:"native")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let suite = "aides.git.test." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let loc = DesktopLocalization(preferences:prefs)
        try await DesktopLocalization.$shared.withValue(loc) {
            for tag in ["en","zh-Hans"] {
                loc.language = tag == "en" ? .english : .simplifiedChinese
                let page = try ComponentPage(envelope["page"] ?? .null, assets:envelope["assets"]?.objectValue ?? [:],
                                             tables:tables,preferences:[tag])
                #expect(page.title == tables[tag]?.text("view.repository.name"))
                #expect(page.assets["$directoryName"] == grant["directoryName"])
                #expect(page.assets["$workspaceHost"]?.stringValue?.isEmpty == false)
                let git = try #require(GitPage(definition:definition,grant:grant,view:view,page:page,data:data))
                #expect(git.clean == false && git.restriction == nil)
                let fields = try #require(page.content["state"])
                let renderer = ComponentRenderer(page:page,data:data,state:.constant(fields),
                    perform:{ _,_ in Issue.record("Unexpected dispatch") },navigate:{ _ in },
                    binding:view,connector:grant,git:git)
                try await capture(renderer,name:"view",tag:tag,folder:folder)
                let restricted = data.mapValues { value in
                    value["reason"] == nil ? value : value.updating("reason",.string("detached"))
                }
                let locked = try #require(GitPage(definition:definition,grant:grant,view:view,page:page,data:restricted))
                #expect(locked.restriction != nil)
                try await capture(GitStatusLine(git:locked).padding(),name:"detached",tag:tag,folder:folder)
                let workspace = Workspace(preview:true)
                workspace.deviceID = UUID()
                workspace.files.board.host = tag == "en" ? workspace.deviceID : UUID()
                if tag != "en" { workspace.previewConnection(WorkspaceConnection(mode:.remote("https://fixture.invalid"))) }
                let picker = Form {
                    Section {
                        ComponentGitPicker(workspace:workspace, draft:.constant(BindingDraft(existing:grant)),
                                           directory:.constant(nil),remote:.constant(nil))
                    }
                    Section {
                        ForEach(definition.items("operations"),id:\.fieldID) { op in
                            Toggle(op.permissionLabel,isOn:.constant(grant.strings("operations").contains(op.fieldID))).toggleStyle(.switch)
                        }
                    } header: { DesktopSectionHeader(L10n.text("Allowed operations")) }
                }.formStyle(.grouped).frame(height:810)
                try await capture(picker,name:"grant",tag:tag,folder:folder)
                for id in ["stage","commit"] {
                    let response = try read(id)
                    let review = try #require(OperationReview(summary:response.text("summary"), detail:response["review"]))
                    #expect(review.operation == id && review.destination.contains("Local host") && review.arguments.contains("Identity"))
                    #expect(review.arguments.contains("Message") == (id == "commit"))
                    #expect(git.allows(try #require(page.action(id))))
                    let sheet = ComponentApprovalSheet(source:page.title,summary:response.text("summary"),
                        detail:response["review"], decide:{ _ in Issue.record("Unexpected decision") })
                    try await capture(sheet,name:id,tag:tag,folder:folder,width:540)
                }
            }
        }
    }

    @MainActor private func capture(_ content:some View,name:String,tag:String,folder:URL,width:CGFloat = 480) async throws {
        let dark = tag != "en"
        let type = DesktopTypography(ui:dark ? 18 : 14)
        let body = content.padding(name=="view" ? 14 : 0).frame(width:width,alignment:.leading)
            .background(Color(nsColor:.windowBackgroundColor)).font(type.uiFont(.body))
            .environment(\.desktopTypography,type).environment(\.colorScheme,dark ? .dark : .light)
            .tint(dark ? .orange : .blue)
        let hosting = NSHostingView(rootView:body)
        let window = NSWindow(contentRect:NSRect(origin:.zero,size:hosting.fittingSize),
                              styleMask:.titled,backing:.buffered,defer:false)
        window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for:.milliseconds(150))
        hosting.layoutSubtreeIfNeeded()
        let image = try #require(hosting.bitmapImageRepForCachingDisplay(in:hosting.bounds))
        hosting.cacheDisplay(in:hosting.bounds,to:image)
        let bytes = try #require(image.representation(using:.png,properties:[:]))
        try bytes.write(to:folder.appending(path:name+"-"+tag+".png"))
    }
}
#endif
