import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct MastoNativeSessionTests {
    typealias J = ComponentJSON

    @Test(arguments: [AppLanguage.english, .simplifiedChinese])
    func audiencesAndUnverifiedOutcomesRemainExplicit(_ language: AppLanguage) {
        let words = MastoNativeWords(language: language)
        let chinese = language == .simplifiedChinese
        let choices = ["private", "direct", "unlisted", "public"].map(words.audience)
        #expect(Set(choices).count == 4)
        #expect(choices.allSatisfy { !$0.contains("·") })
        #expect(choices[1].contains(chinese ? "无端到端加密" : "no end-to-end encryption"))
        #expect(choices[2].contains(chinese ? "仍公开" : "public on profile"))
        #expect(words.notice("unknown").contains(chinese ? "勿重发" : "Do not resend"))
        #expect(words.retry(after: 1) == (chinese ? "请在 1 秒后重试。" : "Retry after 1 second."))
        #expect(words.retry(after: 2) == (chinese ? "请在 2 秒后重试。" : "Retry after 2 seconds."))
    }

    @Test func changingDisplayLanguageKeepsTheReviewedDraftAndDoesNotSend() async throws {
        let host = Host()
        host.client.componentPreferences = ["en"]
        let session = try await host.start()
        session.edit(host.draft)
        session.requestPreview()
        try await approve(session)
        let preview = try #require(session.preview)
        let callCount = host.calls.count
        #expect(host.commands.last?["input"]?["language"] == .string("en"))
        #expect(MastoNativeWords.display(for: host.client).language == .english)

        host.client.componentPreferences = ["zh-Hans"]
        let translated = MastoNativeWords.display(for: host.client)
        #expect(translated.audience(session.draft.visibility) == "关注者和被提及的账号")
        #expect(session.current && session.draft == host.draft && session.draft.language == "en")
        #expect(session.preview?.expiry == preview.expiry)
        #expect(host.calls.count == callCount && host.published.isEmpty)
        session.post()
        try await settle(session)
        #expect(host.commands.last?["input"]?["language"] == .string("en"))
        #expect(host.commands.last?["input"]?["review"] == .string(host.token))
        try await approve(session, allow: false)
        #expect(host.published.isEmpty && session.draft == host.draft)
    }

    @MainActor final class Host {
        let area = UUID(), account = UUID().uuidString, workspace = UUID().uuidString
        var resource = "mastodon.example.org.12"
        var scopes = ["profile","timeline","bookmarks","save","publish"]
        var connected = true, unknown = false, tamper = false, removed = false
        var now = Date.now
        var saved = false
        var bookmarkEvents: [String] = []
        var published = [MastoDraft]()
        let token = UUID().uuidString
        var calls = [J]()
        var commands: [J] { calls.filter { $0.text("action") == "invoke" } }
        let draft = MastoDraft(body:"@you a draft #AI",visibility:"private",language:"en",warning:"",authorship:"assisted")
        let names = MastoNativeAccess.fields.keys.sorted()
        var binding: J {
            .object(["id":.string("view"),"kind":.string("view"),"entry":.string("mastodon"),
                     "enabled":.bool(true),"version":.number(1),"installation":.string("app"),
                     "area":.string(area.uuidString),"connector":.string("grant"),"connectorVersion":.number(2)])
        }
        var definition: J?
        var catalog: J {
            let ops: [J] = names.map { name in
                let effect = name == "post" ? "create" : MastoNativeAccess.writes.contains(name) ? "update" : "read"
                return .object(["id":.string(name),"connection":.string("mastodon"),"resources":.array([.string("resource")]),
                    "availability":.array([.string("view")]),"execution":.object(["adapter":.string("host"),
                        "version":.number(1),"capability":.string("service"),"action":.string(effect),
                        "profile":.object(["id":.string("mastodon")])])])
            }
            let purpose = Dictionary(uniqueKeysWithValues:names.map { ($0,J.array([.string("display")])) })
            let connector = (definition ?? .object(["operations":.array(ops)])).updating("purposeUses",.object(purpose))
            let app = J.object(["id":.string("app"),"manifest":.object(["id":.string("mastodon")]),
                "generation":.string("g1"),"connectors":.object(["mastodon":connector])])
            let grant = J.object(["id":.string("grant"),"kind":.string("connector"),"entry":.string("mastodon"),
                "version":.number(2),"area":.string(area.uuidString),"installation":.string("app"),
                "enabled":.bool(true),"connection":.string(account),"operations":.array(names.map(J.string)),
                "resources":.array([.string(resource)])])
            let identity = J.object(["id":.string(account),"entry":.string("mastodon"),"method":.string("oauth"),
                "declaration":.string("mastodon"),"origin":.string(MastodonSignIn.origin),"installation":.string("app"),
                "scopes":.array(scopes.map(J.string)),"serviceOperations":.array(names.map(J.string))])
            return .object(["workspaceID":.string(workspace),"revision":.number(1),"bindings":.array([binding,grant]),
                "installations":.array([app]),"connections":.array([identity]),
                "accountAccess":.object([account:.object(["status":.string("active")])])])
        }

        func content() throws -> ComponentPage {
            if let directory = ProcessInfo.processInfo.environment["AIDES_TEST_MASTODON"] {
                let root = URL(fileURLWithPath:directory)
                func load(_ name: String) throws -> J {
                    try JSONDecoder().decode(J.self,from:Data(contentsOf:root.appendingPathComponent(name + ".json")))
                }
                definition = try UnpackedComponentFixture(at: root).connector("mastodon")
                let locales = try ["en":load("locales/en"),"zh-Hans":load("locales/zh-Hans")]
                return try ComponentPage(load("views/mastodon"),tables:locales)
            }
            let actions = names.map { name in
                let keys = MastoNativeAccess.fields[name] ?? []
                let input = Dictionary(uniqueKeysWithValues:keys.map { ($0,J.string("$state."+$0)) })
                return J.object(["id":.string(name),"operation":.string(name),"input":.object(input)])
            }
            let layout = names.map { name in
                J.object(["type":.string("result"),"action":.string(name),"itemsKey":.string("items"),
                          "fields":.array([.string("id"),.string("link")])])
            }
            var keys = ["component.name","component.description"]
            keys += "previous_week next_week today start_date new_event move_event event_title all_day_date cancel create_event filter no_results no_visible_entries copy bool.true bool.false".split(separator:" ").map { "ui." + $0 }
            let labels = Dictionary(uniqueKeysWithValues:keys.map { ($0,J.string($0)) })
            let value = J.object(["presentationVersion":.number(4),"title":.string("Mastodon"),
                                  "actions":.array(actions),"layout":.array(layout)])
            return try ComponentPage(value,tables:["en":.object(labels)])
        }

        lazy var client = ComponentClient(area:area) { [unowned self] fields in
            if fields["action"] == .string("catalog") { return self.catalog }
            let command = J.object(fields)
            self.calls.append(command)
            if command.text("action") == "invoke" {
                return .object(["status":.string("waiting"),"approval":command["requestID"] ?? .null,
                                "summary":.string("Review"),"pickup":.bool(true)])
            }
            guard command.text("action") == "approve", let request = self.commands.last,
                  command["approval"] == request["requestID"] else { throw ServerError.invalidResponse }
            if command["allow"] == .bool(false) { return .object(["status":.string("denied")]) }
            return try self.result(request)
        }

        func result(_ request: J) throws -> J {
            let name = request.text("operation")
            let row: J
            switch name {
            case "preview":
                row = (request["input"] ?? .null).updating("id",.string("preview")).updating("author",.string("@me@example.org"))
                    .updating("review",.string(token)).updating("mentions",.string(tamper ? "@someone" : "@you"))
                    .updating("count",.number(20)).updating("limit",.number(500)).updating("rules",.string("Be kind"))
            case "post":
                if unknown { throw ServerError.invalidResponse }
                row = .object(["id":.string("13"),"title":.string("@me@example.org"),"visibility":.string("private"),
                               "link":.string("https://example.org/@me/13"),"readback":.string("notAuthorized")])
            default:
                if name == "bookmark" || name == "unbookmark" { saved = name == "bookmark" }
                row = .object(["id":.string("33"),"author":.string("@other"),"sensitive":.bool(true),
                               "warning":.string("CW"),"body":.string(name == "detail" || tamper ? "hidden" : ""),
                               "visibility":.string("public"),"bookmarked":.bool(saved),
                               "version":.string(String(repeating:name == "detail" ? "b":"a",count:64))])
            }
            let data = J.object(["status":.string(removed ? "removed":"ok"),"resource":.string(resource),
                "account":.string("example.org:12"),"instance":.string("example.org"),
                "asOf":.string(now.ISO8601Format()),"items":.array(removed ? []:[row]),"next":.string("2")])
            return .object(["status":.string("ok"),"data":data])
        }

        func start() async throws -> MastoNativeSession {
            let page = try content()
            await client.refresh(force:true)
            return try #require(MastoNativeSession(client:client,binding:binding,page:page,connected:{ self.connected },
                linksFor:{ _,_,_ in nil },bookmarksChanged:{ self.bookmarkEvents.append($0) },
                posted:{ self.published.append($0); return true },now:{ self.now }))
        }
    }

    func settle(_ session: MastoNativeSession) async throws {
        let until = ContinuousClock.now.advanced(by:.seconds(2))
        while session.busy && ContinuousClock.now < until { await Task.yield() }
        try #require(!session.busy)
    }

    func approve(_ session: MastoNativeSession, paired: Bool = false, allow: Bool = true) async throws {
        try await settle(session)
        let request = try #require(session.pending)
        if paired { await session.pickup(request,interval:.zero) }
        else { session.decide(request,allow:allow) }
        session.decide(request,allow:true)
        try await settle(session)
    }

    @Test func freshDetailAndPrivateBookmark() async throws {
        let host = Host()
        let session = try await host.start()
        #expect(host.calls.isEmpty)
        session.list("bookmarks",author:"",query:"")
        try await approve(session,paired:true)
        let item = try #require(session.rows.first)
        #expect(item.text("body").isEmpty)
        session.changeBookmark(item)
        session.list("bookmarks",author:"other",query:"",page:2)
        #expect(host.commands.count == 1)
        session.list("bookmarks",author:"",query:"",page:2)
        try await approve(session)
        #expect(host.commands.last?["input"]?["page"] == .string("2"))
        session.detail(item)
        try await approve(session)
        let detail = try #require(session.rows.first)
        #expect(detail.text("body") == "hidden")
        session.changeBookmark(item)
        session.changeBookmark(detail)
        try await approve(session)
        #expect(host.commands.last?["input"]?["version"] == detail["version"])
        #expect(session.notice == "bookmark" && host.saved)
        session.list("home",author:"",query:"")
        try await approve(session)
        session.detail(try #require(session.rows.first))
        try await approve(session)
        session.changeBookmark(try #require(session.rows.first))
        try await approve(session,paired:true)
        #expect(session.notice == "unbookmark" && !host.saved)
        #expect(host.bookmarkEvents == ["ok","ok","stale","stale"])
        host.tamper = true
        session.list("home",author:"",query:"")
        try await approve(session)
        #expect(session.result == nil)
        host.tamper = false
        host.removed = true
        session.list("home",author:"",query:"")
        try await approve(session)
        #expect(session.rows.isEmpty && session.notice == "removed")
    }

    @Test func changedIdentityWhileWaitingAndExpiredPreview() async throws {
        let host = Host()
        let session = try await host.start()
        session.edit(host.draft)
        session.requestPreview()
        try await approve(session)
        host.now.addTimeInterval(300)
        session.expirePreview()
        #expect(session.preview == nil && session.notice == "expired")
        session.post()
        #expect(host.commands.count == 1)
        session.requestPreview()
        try await approve(session)
        session.post()
        try await settle(session)
        let ticket = try #require(session.pending)
        host.resource = "mastodon.other.example.org.12"
        await host.client.refresh(force:true)
        #expect(!session.current)
        session.decide(ticket,allow:true)
        await session.pickup(ticket,interval:.zero)
        try await settle(session)
        #expect(host.calls.count == 5 && host.published.isEmpty)
        session.close()
        #expect(session.pending == nil && session.draft == MastoNativeSession.emptyDraft)
    }

    @Test func noSilentAudienceOrAuthorship() async throws {
        let host = Host()
        let session = try await host.start()
        var draft = host.draft
        for field in [\MastoDraft.visibility,\MastoDraft.authorship,\MastoDraft.language] {
            draft = host.draft
            draft[keyPath:field] = ""
            session.edit(draft)
            session.requestPreview()
        }
        draft = host.draft
        draft.body = "@you no disclosure"
        session.edit(draft)
        session.requestPreview()
        draft.visibility = "direct"
        draft.body = "No recipient #AI"
        session.edit(draft)
        session.requestPreview()
        draft.visibility = "private"
        draft.body = String(repeating:"a",count:16_384) + " #AI"
        session.edit(draft)
        session.requestPreview()
        try await settle(session)
        #expect(host.calls.isEmpty)
    }

    @Test(arguments:["denial","edit","expiry","permission","identity","instance","offline","tamper","unknown","paired","success"])
    func publish(_ path: String) async throws {
        let host = Host()
        let session = try await host.start()
        host.tamper = path == "tamper"
        session.edit(host.draft)
        session.requestPreview()
        try await approve(session)
        #expect(session.result == nil)
        switch path {
        case "edit":
            var amended = host.draft
            amended.body = "@changed #AI"
            session.edit(amended)
            session.edit(host.draft)
        case "permission": host.scopes.removeLast(); await host.client.refresh(force:true)
        case "identity": host.resource = "mastodon.example.org.24"; await host.client.refresh(force:true)
        case "instance": host.resource = "mastodon.other.org.12"; await host.client.refresh(force:true)
        case "offline": host.connected = false
        case "tamper": break
        default:
            session.post()
            session.post()
            try await settle(session)
            if path == "expiry" { host.now.addTimeInterval(301) }
            host.unknown = path == "unknown"
            try await approve(session,paired:path == "paired",allow:path != "denial")
            #expect(host.commands.count == 2 && host.calls.count == 4)
            #expect(host.commands.last?["input"]?["review"] == .string(host.token))
            #expect(host.commands.last?["input"]?["mentions"] == .string("@you"))
            #expect(host.calls.last?["input"] == nil)
            if ["denial","expiry"].contains(path) { #expect(host.calls.last?["allow"] == .bool(false)) }
            if ["success","paired"].contains(path) {
                #expect(host.published == [host.draft] && session.rows.first?.text("readback") == "notAuthorized")
            } else {
                #expect(host.published.isEmpty && session.draft == host.draft)
            }
            if path == "unknown" {
                #expect(session.unknown)
                host.now.addTimeInterval(7200)
                session.requestPreview()
            }
            session.post()
            try await settle(session)
            #expect(host.calls.count == 4)
            return
        }
        session.post()
        try await settle(session)
        #expect(host.calls.count == 2)
    }
}

extension MastoNativeSessionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_MASTODON"] != nil))
    func mastodonRender() async throws {
        let host = Host()
        let session = try await host.start()
        #expect(session.access.allowed == Set(host.names))
        for mode in ["timeline","compose"] {
            if mode == "timeline" {
                session.list("home",author:"",query:"")
            } else {
                session.edit(host.draft)
                session.requestPreview()
            }
            try await approve(session)
            let calls = host.calls.count
            for language in [AppLanguage.english, .simplifiedChinese] {
                let words = MastoNativeWords(language: language)
                for theme in [ColorScheme.light,.dark] {
                    for width in [340,720] {
                        let panel = VStack(alignment:.leading) {
                            if mode == "timeline" { MastoNativeTimeline(session:session,words:words) }
                            else { MastoNativeComposer(session:session,words:words) }
                        }
                        .frame(width:CGFloat(width))
                        .environment(\.desktopTypography,DesktopTypography(ui:width == 340 ? 20 : 13))
                        .environment(\.colorScheme,theme)
                        let rendered = try #require(ImageRenderer(content:panel).cgImage)
                        print("Mastodon",mode,language.rawValue,theme,rendered.width,rendered.height)
                        #expect(rendered.width == width)
                        #expect(rendered.height > 150)
                    }
                }
            }
            #expect(calls == host.calls.count)
        }
    }
}
