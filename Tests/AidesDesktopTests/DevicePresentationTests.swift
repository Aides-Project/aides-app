import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct DevicePresentationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_DEVICE_EVIDENCE"] != nil))
    func nativeDeviceScreens() throws {
        let folder = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_DEVICE_EVIDENCE"]))
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let suite = "aides.multi." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        let workspace = Workspace(preview:true)
        let host = PairedDevice(name:"Studio"), peer = PairedDevice(name:"MacBook")
        let chat = Chat(title:"Fixture",role:.task)
        workspace.state.devices = [host,peer]
        workspace.state.chats = [chat]
        workspace.deviceID = peer.id
        let item = SavedWorkspace(identity:.init(id:UUID(),path:"/Fixture/Workspace",volume:1,directory:4,database:7),
                                  name:"Personal",owner:"MacBook",lastUsed:.now)
        let remote = "https://studio.example.test"
        workspace.previewConnection(.init(mode:.remote(remote),retained:[item]))
        let files = workspace.files
        files.board.host = host.id
        let listing = ["Draft.pdf","Research.pdf","Guide.pdf"].map { FileEntry($0,stamp:"fixture") }
        let grant = FolderGrant(workspace:UUID(),device:peer.id,area:nil,project:nil,label:"Inbox",listing:listing)
        files.board.profiles = [.init(host.id,alias:"Studio",enabled:true),.init(peer.id,alias:"MacBook",enabled:true,grant:grant)]
        let turn = DeviceTurn(id:UUID(),chat:chat.id,origin:peer.id,host:host.id,target:nil,action:.organize,clarify:true,cloud:false)
        files.board.turns = [turn]
        let steps = listing.map { FileStep(source:$0,name:$0.name,folder:"PDF",conflict:$0.name == "Draft.pdf") }
        let basis = FileBasis(run:turn.id,caller:peer.id,origin:peer.id,grant:grant,policy:nil,action:.organize,steps:steps)
        let ticket = FileTicket(basis,fingerprint:"test")
        var finished = ticket
        finished.approver = host.id
        finished.status = .failed
        finished.outcomes = [.skipped,.failed,.done]
        var count = 0
        try DesktopLocalization.$shared.withValue(local) {
            for lang in [AppLanguage.english,.simplifiedChinese] {
                local.language = lang
                for scheme in [ColorScheme.light,.dark] {
                    let dark = scheme == .dark
                    let width:CGFloat = dark ? 418 : 520
                    @MainActor func shot(_ name:String,_ content:some View,height:CGFloat) throws {
                        let view = NSHostingView(rootView:content.frame(width:width,height:height)
                            .background(Color(nsColor:.windowBackgroundColor))
                            .environment(\.desktopTypography,DesktopTypography(ui:dark ? 18 : 13))
                            .environment(\.colorScheme,scheme))
                        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:width,height:height),
                                              styleMask:.borderless,backing:.buffered,defer:false)
                        window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                        window.isReleasedWhenClosed = false
                        window.contentView = view
                        view.layoutSubtreeIfNeeded()
                        let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                        view.cacheDisplay(in:view.bounds,to:image)
                        let data = try #require(image.representation(using:.png,properties:[:]))
                        let file = name + "-" + lang.rawValue + (dark ? "-dark-large" : "-light") + ".png"
                        try data.write(to:folder.appending(path:file))
                        window.close()
                        count += 1
                    }
                    try shot("switch",WorkspaceChoiceView(item:item,target:remote){ _ in },height:dark ? 420 : 340)
                    workspace.connectionError = nil
                    try shot("server",ServerDeviceSettingsView(workspace:workspace),height:650)
                    workspace.connectionError = ConnectionChangeError.invalidProgress.localizedDescription
                    try shot("recovery",ServerDeviceSettingsView(workspace:workspace),height:700)
                    workspace.connectionError = nil
                    files.board.profiles[1].enabled = false
                    files.board.profiles[1].grant = nil
                    try shot("devices",ServerDeviceSettingsView(workspace:workspace,devicesOnly:true),height:520)
                    files.board.profiles[1].enabled = true
                    files.board.profiles[1].grant = grant
                    try shot("target",TargetPicker(workspace:workspace,chat:chat){}.padding(),height:84)
                    try shot("clarify",DeviceFilePanel(workspace:workspace,chat:chat),height:440)
                    try shot("approval",FileReview(workspace:workspace,ticket:ticket).padding(),height:380)
                    try shot("receipt",FileReview(workspace:workspace,ticket:finished).padding(),height:380)
                }
            }
        }
        #expect(count == 32)
    }
}
