import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct LocationDisplayTests {
    @Test func distinctStatusAndRecoveryCopy() throws {
        let states = ["local","cloudOnly","downloading","pendingUpload","synced","conflict","error","unknown"]
        let outputs = states.compactMap(LocationText.state)
        #expect(Set(outputs).count == states.count)
        #expect(LocationText.state("bad") == LocationText.state("unknown"))
        #expect(LocationText.state(nil) == nil)
        #expect(L10n.lookup("Synced to iCloud",language:.simplifiedChinese) == "已同步到 iCloud")
        #expect(L10n.lookup("Waiting to upload",language:.simplifiedChinese) == "等待上传")
        #expect(L10n.lookup("Locations",language:.english) == "Locations")
        #expect(L10n.lookup("Locations",language:.simplifiedChinese) == "位置")
        let conditions: [FileLocationStatus] = [.paused,.expired,.empty,.offline,.partial,.unknown,.conflict,.locked]
        #expect(Set(conditions.map(\.locationNotice)).count == conditions.count)
    }

    #if DEBUG
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_LOCATIONS_EVIDENCE"] != nil))
    func syntheticFileWindows() async throws {
        // Swift Testing runs without NSApplication.run(). Finish launching the
        // test process so SwiftUI exposes its own window accessibility tree.
        let app = AXUIElementCreateApplication(getpid())
        var ownWindows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app,kAXWindowsAttribute as CFString,&ownWindows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let url = try #require(ProcessInfo.processInfo.environment["AIDES_LOCATIONS_EVIDENCE"])
        let output = URL(fileURLWithPath:url,isDirectory:true)
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
        let suite = "aides.test.files." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let language = DesktopLocalization(preferences:defaults)
        // SwiftUI can perform later body passes outside the task-local
        // language. Keep those in this opt-in test process's volatile domain.
        let shared = UserDefaults.standard
        let original = shared.volatileDomain(forName:UserDefaults.argumentDomain)
        defer { shared.setVolatileDomain(original,forName:UserDefaults.argumentDomain) }
        let workspace = Workspace(), host = UUID(), device = UUID()
        let scope = LocationScope(workspace:UUID(),area:UUID(),project:nil)
        workspace.deviceID = device
        workspace.files.board.host = host
        workspace.files.board.profiles = [.init(host,alias:"Mac Studio"),.init(device,alias:"MacBook")]
        let client = ComponentClient(area:scope.area) { _ in throw ServerError.invalidResponse }
        func row(_ provider:FileLocationProvider,_ name:String,account:String? = nil,
                 target: UUID? = nil,status:FileLocationStatus = .available) -> FileLocation {
            let ref = FileLocationReference(workspace:scope.workspace,area:scope.area,page:UUID(),binding:UUID(),revision:"1")
            return .init(reference:ref,provider:provider,name:provider == .apple ? "Files" : "Reports",account:account,
                         device:target,root:name,status:status,actions:status == .available ? [.browse,.download,.details,.preview] : [])
        }
        let cloud = row(.apple,"Design · iCloud Drive",target:host)
        let rows = [cloud,row(.apple,"Design",target:device),row(.onedrive,"Reports",account:"School"),
                    row(.onedrive,"Reports",account:"School"),row(.webdav,"Drafts",account:"Work",status:.paused),
                    row(.googledrive,"Presentations",account:"Studio",status:.expired)]
        let groups = LocationSection.sections(rows,workspace:workspace)
        #expect(groups.count == 5)
        #expect(groups.first { $0.id.provider == .onedrive }?.rows.count == 2)
        let folder = FileLocationItem(id:"F",name:"Final",kind:"folder",version:"1",actions:[.browse,.details])
        let items = [folder] + ["cloudOnly","local","downloading","pendingUpload","synced","conflict","error","unknown"]
            .enumerated().map { index,status in
                FileLocationItem(id:String(index),name:"Report \(index+1).pdf",kind:"file",version:"1",
                                 size:36020,status:status,actions:status == "cloudOnly" ? [.download,.details] : [.details])
            }
        try await DesktopLocalization.$shared.withValue(language) {
            for narrow in [false,true] {
                let target: AppLanguage = narrow ? .simplifiedChinese : .english
                var overrides = original
                overrides["aides.language"] = target.rawValue
                shared.setVolatileDomain(overrides,forName:UserDefaults.argumentDomain)
                language.language = target
                #expect(language.language == target)
                #expect(L10n.text("Locations") == (narrow ? "位置" : "Locations"))
                let model = FileLocationSession(scope:scope,client:client,device:device,connected:{true}) { call in
                    if call.action == nil { return .init(status:.available,locations:rows) }
                    guard call.reference == cloud.id,call.action == .browse else { throw ServerError.invalidResponse }
                    return .init(status:.available,items:items)
                }
                let size = NSSize(width:narrow ? 339 : 880,height:680)
                let typography = DesktopTypography(ui:narrow ? 19 : 14)
                let destination = AreaDestination(id: "files", title: narrow ? "文件" : "Files", qualifier: nil,
                    source: "Files", installation: .init(id: "files", generation: "1"), epoch: client.epoch)
                let root = FilePageModes(page: .organizer) {
                    Text("Organizer")
                } management: {
                    WorkspaceManageFeaturesButton(page: destination) { _ in Issue.record("Unexpected navigation") }
                } locations: {
                    LocationsContent(workspace: workspace, title: destination.title) { model }
                }
                    .frame(width:size.width,height:size.height)
                    .background(Color(nsColor:.windowBackgroundColor))
                    .environment(\.desktopTypography,typography)
                    .environment(\.desktopAccent,DesktopAccent(narrow ? .orange : .blue))
                    .environment(\.colorScheme,narrow ? .dark : .light)
                    .font(typography.uiFont(.body))
                let window = NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:[.titled,.closable,.resizable],
                                      backing:.buffered,defer:false)
                window.appearance = NSAppearance(named:narrow ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                let hosting = NSHostingView(rootView:root)
                window.contentView = hosting
                // Query only this process, without requesting system access.
                try #require(AXUIElementCopyAttributeValue(app,kAXWindowsAttribute as CFString,&ownWindows) == .success)
                _ = hosting.accessibilityHitTest(window.convertPoint(toScreen:.init(x:20,y:20)))
                for phase in ["locations","directory","download"] {
                    if phase == "directory" { model.open(cloud); await model.task?.value }
                    if phase == "download" { model.select(items[1]) }
                    hosting.layoutSubtreeIfNeeded()
                    try await Task.sleep(for:.milliseconds(350))
                    hosting.layoutSubtreeIfNeeded()
                    #expect(model.locations == rows)
                    if phase == "directory" {
                        #expect(model.directory?.items == items)
                        // A container identifier can otherwise replace every SwiftUI
                        // child identifier, including the native search field.
                        var pending: [AnyObject] = [hosting]
                        var seen = Set<ObjectIdentifier>()
                        var fields = [AnyObject]()
                        var titles = [CGRect]()
                        var headers = [String]()
                        var actions = [String]()
                        while let node = pending.popLast(), seen.count < 500 {
                            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                            if let id = node.accessibilityIdentifier?() { actions.append(id) }
                            if node.accessibilityIdentifier?() == "location-search" { fields.append(node) }
                            if node.accessibilityIdentifier?() == "workspace-page-title", let frame = node.accessibilityFrame?() {
                                titles.append(hosting.convert(window.convertFromScreen(frame), from: nil))
                            }
                            if node.accessibilityIdentifier?() == "file-copy-inbox", let name = node.accessibilityLabel?() {
                                headers.append(name)
                            }
                            pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                        }
                        try #require(titles.count == 1)
                        #expect(abs(titles[0].minX - 20) <= 1 && abs(titles[0].midY - 25) <= 1)
                        let title: NSString = narrow ? "文件" : "Files"
                        let font = NSFont.systemFont(ofSize: typography.pointSize(for: .title3))
                        let expected = title.size(withAttributes: [.font: font]).width
                        #expect(titles[0].width >= expected - 1)
                        #expect(headers == [L10n.text("File copy requests")])
                        #expect(actions.filter { $0 == "component-page-manage-files" }.count == 1)
                        #expect(actions.contains("file-page-mode"))
                        try #require(fields.count == 1)
                        let field = fields[0]
                        #expect(field.accessibilityRole?() == .textField)
                        #expect(field.accessibilityLabel?() == L10n.text("Search this folder"))
                    }
                    if phase == "download" { #expect(model.selected == items[1]) }
                    let image = try #require(hosting.bitmapImageRepForCachingDisplay(in:hosting.bounds))
                    hosting.cacheDisplay(in:hosting.bounds,to:image)
                    let png = try #require(image.representation(using:.png,properties:[:]))
                    try png.write(to:output.appending(path:phase + (narrow ? "-zh-dark.png" : "-en-light.png")))
                }
            }
        }
    }
    #endif
}
