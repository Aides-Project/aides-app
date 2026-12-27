#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentMailReplyTests {
    typealias JSON = ComponentJSON
    nonisolated private static let path = ProcessInfo.processInfo.environment["AIDES_MAIL_REPLY_PACKAGE"]

    @Test func incompleteOrAlreadyForwardedInputIsRejected() {
        let source = JSON.object(["id":.string(UUID().uuidString)])
        let sender = MailReplyDestination(binding:.null,label:"Example")
        for token in ["","imap1.id.sent.other","missing-fields"] {
            let state = JSON.object(["source":.string(token),"from":.string("me@example.test"),"sourceTitle":.string("Original")])
            #expect(MailReplyDraft(source:source,sender:sender,epoch:UUID(),state:state) == nil)
        }
    }

    @Test(.enabled(if:Self.path != nil), arguments:["imap","icloud"])
    func scopedEditor(_ profile:String) async throws {
        let packagePath = try #require(Self.path)
        func read(_ name:String) throws -> JSON {
            let url = URL(fileURLWithPath:packagePath).appending(path:name)
            return try JSONDecoder().decode(JSON.self,from:Data(contentsOf:url))
        }
        let outgoing = profile == "imap" ? "smtp" : "icloudsmtp"
        let address = profile == "imap" ? "me@example.test" : "sender@icloud.com"
        let unpacked = try UnpackedComponentFixture(at: URL(filePath: packagePath))
        let source = try unpacked.connector(profile)
        let destination = try unpacked.connector(outgoing)
        let tables = try ["en":read("locales/en.json"),"zh-Hans":read("locales/zh-Hans.json")]
        let manifest = unpacked.manifest
        let area = UUID(), install = UUID().uuidString
        let item = JSON.object(["id":.string(install),"manifest":manifest,
            "connectors":.object([profile:source,outgoing:destination]),"locales":.object(tables),
            "presentations":.object(["view."+profile:.number(4),"view."+outgoing:.number(4)])])
        func rows(_ entry:String,_ definition:JSON,scopes:[String]) throws -> (JSON,JSON,JSON) {
            let account = JSON.object(["id":.string(UUID().uuidString),"entry":.string(entry),
                "declaration":.string(entry),"method":.string("appPassword"),"installation":.string(install),
                "origin":try #require(definition.items("connections").first?["origin"]),"name":.string("Studio"),
                "scopes":.array(scopes.map(JSON.string))])
            let link = JSON.object(["area":.string(area.uuidString),"installation":.string(install),
                "entry":.string(entry),"kind":.string("connector"),"id":.string(UUID().uuidString),"enabled":.bool(true),
                "version":.number(1),"connection":account["id"]!,
                "operations":.array(definition.items("operations").map { .string($0.fieldID) })])
            let view = link.updating("id",.string(UUID().uuidString)).updating("kind",.string("view"))
                .updating("connector",link["id"]).updating("connectorVersion",link["version"])
                .updating("operations",nil).updating("connection",nil)
            return (account,link,view)
        }
        let (receiver,imap,page) = try rows(profile,source,scopes:["mail.body","mail.list"])
        let (account,smtp,writer) = try rows(outgoing,destination,scopes:["mail.draft","mail.send"])
        let (blocked,blockedSMTP,blockedWriter) = try rows(outgoing,destination,scopes:["mail.send"])
        let viewers = [page,writer,blockedWriter,writer.updating("id",.string(UUID().uuidString))
            .updating("area",.string(UUID().uuidString)),writer.updating("id",.string(UUID().uuidString))
            .updating("installation",.string(UUID().uuidString)),writer.updating("id",.string(UUID().uuidString))
            .updating("connectorVersion",.number(2))]
        let catalog = JSON.object(["revision":.number(1),"installations":.array([item]),
            "connections":.array([receiver,account,blocked]),"bindings":.array([imap,smtp,blockedSMTP] + viewers)])
        let client = ComponentClient(area:area) { input in
            #expect(input["action"] == .string("catalog"))
            return catalog
        }
        await client.refresh(force:true)
        let options = client.mailSenders(for:page)
        #expect(options.map(\.binding) == [writer])
        #expect(client.mailSenders(for:writer).isEmpty)
        #expect(client.mailSenders(for:page.updating("version",.number(2))).isEmpty)
        let fields = JSON.object(["from":.string(address),"to":.string("team@example.test"),"cc":.string(""),
            "bcc":.string("blind@example.test"),"replyTo":.string(""),"subject":.string("Re: Proposal"),
            "body":.string("Thanks.\n\n> Proposal"),"source":.string("original"),"sourceTitle":.string("Proposal"),
            "attachments":.string("do-not-transfer"),"attachmentNames":.string("private.txt"),
            "local":.string("imap-local"),"revision":.string("imap-revision"),"writing":.bool(true)])
        let target = try #require(options.first)
        let draft = try #require(MailReplyDraft(source:page,sender:target,epoch:client.epoch,state:fields))
        #expect(draft.current(client))
        func data(_ address:String) -> [String:JSON] {
            ["identities":.object(["status":.string("ok"),"items":.array([.object([
                "identity":.string("selected"),"from":.string(address),"bcc":.string("never@example.test")])])])]
        }
        let suite = "aides.mail.reply." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        try await DesktopLocalization.$shared.withValue(local) {
            for language in ["en","zh-Hans"] {
                local.language = language == "en" ? .english : .simplifiedChinese
                let loaded = try ComponentPage(read("views/" + outgoing + ".json"),tables:tables,preferences:[language])
                #expect(client.canContinueMail(loaded,view:writer))
                let allowed = try #require(client.standaloneWriter(loaded,binding:writer))
                #expect(allowed.operations.contains("send") && !allowed.operations.contains("attach"))
                let plan = InboxSources(page:loaded,account:allowed)
                #expect(!plan.available.contains("filelist"))
                let initial = try #require(loaded.content["state"])
                #expect(plan.initial(on:loaded,fields:initial,continuing:false).isEmpty)
                #expect(plan.initial(on:loaded,fields:initial,continuing:true) == ["identities"])
                #expect(draft.opening(loaded,state:initial,data:data("other@example.test")) == nil)
                #expect(draft.opening(loaded,state:initial,data:[:]) == nil)
                let identity = data(address)
                let copy = try #require(draft.opening(loaded,state:initial,data:identity))
                for name in ["attachments","attachmentNames","local","revision"] { #expect(copy[name] == .string("")) }
                for name in ["from","to","cc","bcc","replyTo","subject","body","sourceTitle"] { #expect(copy[name] == fields[name]) }
                #expect(copy.flag("writing") && copy["identity"] == .string("selected"))
                #expect(copy["source"] == .string("imap1." + page.fieldID + ".selected.original"))
                var form = ComponentActionForm(fields:copy)
                let stage = try #require(loaded.action("draft"))
                let send = try #require(loaded.action("send"))
                let payload = try form.begin(stage,row:.null,data:identity,page:loaded)
                #expect(payload["source"] == copy["source"])
                let result = payload.updating("status",.string("verified"))
                    .updating("id",.string("staged")).updating("version",.string("version"))
                form.result = result
                let staged = form.stagedMailRow(loaded)
                #expect(staged == .null)
                var edited = form
                edited.fields = copy.updating("body",.string("Edited"))
                #expect(edited.stagedMailRow(loaded) == nil)
                #expect(throws:(any Error).self) { try edited.begin(send,row:.null,data:identity,page:loaded) }
                let submitted = try form.begin(send,row:.null,data:identity,page:loaded)
                #expect(submitted["source"] == copy["source"] && submitted["id"] == .string("staged"))
                #expect(submitted["identity"] == .string("selected") && submitted["version"] == .string("version"))
                #expect(throws:(any Error).self) { try form.begin(send,row:.null,data:identity,page:loaded) }
                if profile == "imap" {
                    let view = ComponentRenderer(page:loaded,data:identity,state:.constant(copy),result:result,resultAction:"draft",
                        perform:{ _,_ in },navigate:{ _ in },binding:writer,connector:smtp,inbox:allowed,stagedMailRow:staged)
                    try await capture(view,name:"sender",language:language)
                    let menu = MailReplyMenu(workspace:Workspace(preview:true),client:client,source:page,fields:fields)
                    try await capture(menu,name:"continue",language:language)
                }
            }
        }
        client.invalidate()
        #expect(!draft.current(client))
    }

    private func capture(_ view:some View,name:String,language:String) async throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_MAIL_REPLY_CAPTURE"] else { return }
        let folder = URL(fileURLWithPath:path)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let dark = language != "en"
        let type = DesktopTypography(ui:dark ? 18 : 14)
        let body = view.padding(16).frame(width:dark ? 420 : 570,alignment:.leading)
            .background(Color(nsColor:.windowBackgroundColor))
            .environment(\.desktopTypography,type).environment(\.colorScheme,dark ? .dark : .light)
            .font(type.uiFont(.body))
        let hosting = NSHostingView(rootView:body)
        let window = NSWindow(contentRect:NSRect(origin:.zero,size:hosting.fittingSize),
                              styleMask:[.titled],backing:.buffered,defer:false)
        window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for:.milliseconds(100))
        hosting.layoutSubtreeIfNeeded()
        let image = try #require(hosting.bitmapImageRepForCachingDisplay(in:hosting.bounds))
        hosting.cacheDisplay(in:hosting.bounds,to:image)
        let bytes = try #require(image.representation(using:.png,properties:[:]))
        try bytes.write(to:folder.appending(path:name+"-"+language+".png"))
    }
}
#endif
